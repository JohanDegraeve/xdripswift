//
//  TroubleshootingLogTests.swift
//  xdripTests
//
//  Created by Paul Plant on 14/8/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
import Combine
import os
@testable import xdrip

final class TroubleshootingLogTests: XCTestCase {
    @MainActor
    func testConcurrentDeveloperTraceWritesSurviveRotationWithoutLostLines() throws {
        let defaults = UserDefaults.standard
        let osLog = defaults.object(forKey: UserDefaults.Key.OSLogEnabled.rawValue)
        let nsLog = defaults.object(forKey: UserDefaults.Key.NSLogEnabled.rawValue)
        defaults.OSLogEnabled = false
        defaults.NSLogEnabled = false
        defer {
            defaults.set(osLog, forKey: UserDefaults.Key.OSLogEnabled.rawValue)
            defaults.set(nsLog, forKey: UserDefaults.Key.NSLogEnabled.rawValue)
        }
        let marker = "TraceConcurrency-\(UUID().uuidString)"
        let padding = String(repeating: "x", count: 1024)
        let log = OSLog(subsystem: ConstantsLog.subSystem, category: "TraceConcurrencyTest")
        // More than one complete trace file, written from concurrent BLE/network-style queues.
        // Retained files must contain each complete message exactly once across rotation.
        DispatchQueue.concurrentPerform(iterations: 3600) { index in
            trace("%{public}@", log: log, category: "TraceConcurrencyTest", type: .info, "\(marker)-\(index) \(padding)")
        }
        let directory = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let lines = (0..<ConstantsTrace.maximumAmountOfTraceFiles).flatMap { index -> [String] in
            let path = directory.appendingPathComponent("\(ConstantsTrace.traceFileName).\(index).log")
            return ((try? String(contentsOf: path, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        }.filter { $0.contains(marker) }
        XCTAssertEqual(lines.count, 3600)
        XCTAssertEqual(Set(lines).count, 3600)
        XCTAssertTrue(lines.allSatisfy { $0.hasSuffix(padding) })
    }

    private let referenceDate = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    func testIssueReportExistsOnlyInsideRevealedAdvancedRows() throws {
        let previousAdvancedVisibility = UserDefaults.standard.showDeveloperSettings
        UserDefaults.standard.showDeveloperSettings = false
        defer { UserDefaults.standard.showDeveloperSettings = previousAdvancedVisibility }

        let sections = SettingsListFactory.makeRootSections(
            coreDataManager: nil,
            selectedFollowerActions: .none,
            presenter: SettingsActionPresenter(router: SettingsRouter())
        )
        let troubleshootingID = SettingsRootSection.troubleshooting.rawValue * 10
        let aboutID = SettingsRootSection.about.rawValue * 10
        let advancedID = SettingsRootSection.advanced.rawValue * 10
        let troubleshootingIndex = try XCTUnwrap(sections.firstIndex { $0.id == troubleshootingID })
        let aboutIndex = try XCTUnwrap(sections.firstIndex { $0.id == aboutID })
        let advancedIndex = try XCTUnwrap(sections.firstIndex { $0.id == advancedID })

        XCTAssertLessThan(troubleshootingIndex, aboutIndex)
        XCTAssertLessThan(aboutIndex, advancedIndex)
        XCTAssertFalse(sections.contains { $0.id == troubleshootingID + 1 })

        let activityLogSection = sections[troubleshootingIndex].section()
        XCTAssertEqual(activityLogSection.title, Texts_SettingsView.troubleshootingTitle)
        XCTAssertEqual(activityLogSection.iconSymbolName, ConstantsSettingsIcons.troubleshootingSettingsIcon)
        XCTAssertEqual(activityLogSection.rows.map(\.id), ["trace.troubleshootingLog"])
        XCTAssertEqual(activityLogSection.rows.first?.title, Texts_SettingsView.viewActivityLog)
        XCTAssertNil(activityLogSection.footer)

        let advancedSectionModel = try XCTUnwrap(sections.first { $0.id == advancedID })
        let advancedSection = advancedSectionModel.section()
        XCTAssertEqual(
            advancedSection.rows.filter(\.isVisible).map(\.id),
            ["developer.showDeveloperSettings"]
        )

        let reportingModel = try XCTUnwrap(sections.first { $0.id == advancedID + 1 })
        let optionsModel = try XCTUnwrap(sections.first { $0.id == advancedID + 2 })
        XCTAssertTrue(reportingModel.section().rows.filter(\.isVisible).isEmpty)
        XCTAssertTrue(optionsModel.section().rows.filter(\.isVisible).isEmpty)
        XCTAssertNotNil(advancedSection.title)
        XCTAssertNotNil(advancedSection.iconSymbolName)
        XCTAssertNil(reportingModel.section().title)
        XCTAssertNil(reportingModel.section().iconSymbolName)
        XCTAssertNil(optionsModel.section().title)
        XCTAssertNil(optionsModel.section().iconSymbolName)

        UserDefaults.standard.showDeveloperSettings = true
        XCTAssertEqual(advancedSectionModel.section().rows.map(\.id), ["developer.showDeveloperSettings"])
        let reportRows = reportingModel.section().rows.filter(\.isVisible)
        XCTAssertEqual(reportRows.map(\.id), ["trace.debugLevel", "developer.issueReport"])
        let previousDebugLevel = UserDefaults.standard.addDebugLevelLogsInTraceFileAndNSLog
        defer { UserDefaults.standard.addDebugLevelLogsInTraceFileAndNSLog = previousDebugLevel }
        guard case let .toggle(isOn, setIsOn, _) = reportRows[0].control else {
            return XCTFail("Use Debug Level must retain its existing setting")
        }
        setIsOn(!previousDebugLevel)
        XCTAssertEqual(isOn(), !previousDebugLevel)
        XCTAssertEqual(UserDefaults.standard.addDebugLevelLogsInTraceFileAndNSLog, !previousDebugLevel)
        let options = optionsModel.section().rows.filter(\.isVisible).map(\.id)
        XCTAssertTrue(options.contains("developer.translateOnlineHelp"))
        XCTAssertFalse(options.contains("developer.issueReport"))
        XCTAssertFalse(options.contains("trace.debugLevel"))
        let issueReportRow = try XCTUnwrap(reportRows.last)
        XCTAssertEqual(issueReportRow.title, Texts_SettingsView.shareIssueReport)
        guard case let .settingsScreen(makeScreen)? = issueReportRow.action else {
            return XCTFail("Issue Report must open a child Settings screen")
        }

        let issueReportScreen = makeScreen()
        XCTAssertEqual(issueReportScreen.title, Texts_SettingsView.issueReportTitle)
        let reportSections = issueReportScreen.makeSections(SettingsActionPresenter(router: SettingsRouter()))
        XCTAssertEqual(reportSections.count, 4)
        XCTAssertEqual(reportSections.flatMap { $0.section().rows.map(\.id) },
                       ["trace.warning", "trace.includeWatchLogs", "trace.sendTraceFile", "trace.shareReport"])
        XCTAssertEqual(reportSections[1].section().footer, Texts_SettingsView.reportWatchFooter)
        XCTAssertEqual(reportSections[2].section().footer, Texts_SettingsView.reportSendFooter)
        XCTAssertEqual(reportSections[3].section().footer, Texts_SettingsView.reportShareFooter)
    }

    func testTwentyFourHourRetentionRemovesOnlyOlderEntries() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.app(.started), timestamp: referenceDate.addingTimeInterval(-24 * 60 * 60 - 1)))
        fixture.store.record(.standard(.app(.terminated), timestamp: referenceDate.addingTimeInterval(-24 * 60 * 60)))
        fixture.store.record(.standard(.app(.started), timestamp: referenceDate))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [.app(.started), .app(.terminated)])
    }

    func testProductionCapsFitOneDayOfHeartbeatsAndOneMinuteReadings() throws {
        XCTAssertEqual(TroubleshootingLogStore.retentionPeriod, 24 * 60 * 60)
        XCTAssertEqual(TroubleshootingLogStore.maximumEntryCount, 5_000)
        XCTAssertEqual(TroubleshootingLogStore.maximumFileSize, 1_024 * 1_024)

        let heartbeats = (0 ..< 2_880).map { offset in
            TroubleshootingLogEntry.standard(
                .heartbeatReceived,
                timestamp: referenceDate.addingTimeInterval(TimeInterval(offset * 30))
            )
        }
        let readings = (0 ..< 1_440).map { offset in
            let timestamp = referenceDate.addingTimeInterval(TimeInterval(offset * 60))
            return TroubleshootingLogEntry.standard(
                .glucoseAccepted(mgDl: 100, source: .nightscout, measuredAt: timestamp),
                timestamp: timestamp
            )
        }
        let encodedByteCount = try (heartbeats + readings).reduce(into: 0) { byteCount, entry in
            byteCount += try JSONEncoder.troubleshooting.encode(entry).count + 1
        }

        XCTAssertLessThan(heartbeats.count + readings.count, TroubleshootingLogStore.maximumEntryCount)
        XCTAssertLessThan(encodedByteCount, TroubleshootingLogStore.maximumFileSize)
    }

    func testEveryProcessLaunchIsRetainedWithoutRequiringTerminationCallback() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        // A force-close, jetsam or suspended-process eviction commonly has no termination callback.
        // `Trace.initialize` still emits exactly one start in the replacement process, and both
        // launches must remain visible so a reading gap cannot look like one uninterrupted session.
        fixture.store.record(.standard(.app(.started), timestamp: referenceDate))
        fixture.store.record(.standard(.app(.started), timestamp: referenceDate.addingTimeInterval(1)))
        fixture.store.record(.standard(.app(.terminated), timestamp: referenceDate.addingTimeInterval(60)))
        fixture.store.record(.standard(.app(.terminated), timestamp: referenceDate.addingTimeInterval(61)))
        fixture.store.record(.standard(.app(.started), timestamp: referenceDate.addingTimeInterval(120)))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .app(.started),
            .app(.terminated),
            .app(.started),
            .app(.started)
        ])
    }

    func testBluetoothKeepsOnlyMeaningfulFailureAndReconnection() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        // A direct CGM's normal radio cycle may connect and disconnect for every reading. Those
        // healthy transitions must not crowd out glucose values, while an actual failure and the
        // first connection that proves recovery must remain together.
        fixture.store.record(.detailed(.bluetooth(.disconnected), timestamp: referenceDate))
        fixture.store.record(.standard(.bluetooth(.connected), timestamp: referenceDate.addingTimeInterval(1)))
        fixture.store.record(.standard(.bluetooth(.connectionFailed), timestamp: referenceDate.addingTimeInterval(2)))
        fixture.store.record(.standard(.bluetooth(.connectionFailed), timestamp: referenceDate.addingTimeInterval(3)))
        fixture.store.record(.standard(.bluetooth(.connected), timestamp: referenceDate.addingTimeInterval(4)))
        fixture.store.record(.standard(.bluetooth(.connected), timestamp: referenceDate.addingTimeInterval(5)))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .bluetooth(.connectionRestored),
            .bluetooth(.connectionFailed)
        ])
    }

    func testNamedBluetoothDiscoveryMilestonesAreRetainedWithoutRoutineConnectionChurn() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        let addedName = try XCTUnwrap(TroubleshootingBluetoothDeviceName("  L3-HeartBeat\nDevice  "))
        let existingName = try XCTUnwrap(TroubleshootingBluetoothDeviceName("DXCM12"))

        fixture.store.record(.standard(
            .bluetoothDevice(name: addedName, activity: .added),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: addedName, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.detailed(
            .bluetooth(.disconnected),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: existingName, activity: .reconnectedToExisting),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries)

        XCTAssertEqual(entries.map(report.message(for:)), [
            "Reconnected to existing Bluetooth device: DXCM12.",
            "Added new Bluetooth device: L3-HeartBeat Device."
        ])
    }

    func testNamedBluetoothRecoveryIsKeptOnlyAfterFailure() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        let heartbeatName = try XCTUnwrap(TroubleshootingBluetoothDeviceName("L3-HeartBeat"))

        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .connected),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .bluetooth(.connectionFailed),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries)

        XCTAssertEqual(entries.map(report.message(for:)), [
            "Reconnected to existing Bluetooth device: L3-HeartBeat.",
            "Bluetooth could not connect and will try again."
        ])
    }

    func testNamedBluetoothUserLifecycleActionsAreRetainedWithOneConnectionOutcome() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        let heartbeatName = try XCTUnwrap(TroubleshootingBluetoothDeviceName("L3-HeartBeat"))

        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .connectionRequested),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        // The next healthy radio cycle is automatic and must not create another row.
        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .disconnected),
            timestamp: referenceDate.addingTimeInterval(3)
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: heartbeatName, activity: .removed),
            timestamp: referenceDate.addingTimeInterval(4)
        ))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries)

        XCTAssertEqual(entries.map(report.message(for:)), [
            "Removed Bluetooth device: L3-HeartBeat.",
            "Disconnected Bluetooth device: L3-HeartBeat.",
            "Bluetooth connected to device: L3-HeartBeat.",
            "Connection requested for Bluetooth device: L3-HeartBeat."
        ])
    }

    func testNamedConnectionOutcomeMustMatchTheUserRequestedDevice() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        let requestedName = try XCTUnwrap(TroubleshootingBluetoothDeviceName("L3-HeartBeat"))
        let unrelatedName = try XCTUnwrap(TroubleshootingBluetoothDeviceName("M5Stack"))

        fixture.store.record(.standard(
            .bluetoothDevice(name: requestedName, activity: .connectionRequested),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .bluetoothDevice(name: unrelatedName, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(1)
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .bluetoothDevice(name: requestedName, activity: .connectionRequested)
        ])
    }

    func testBluetoothDeviceNameIsBoundedForSharedReports() throws {
        let name = try XCTUnwrap(TroubleshootingBluetoothDeviceName(String(repeating: "A", count: 100)))

        XCTAssertEqual(name.value.count, TroubleshootingBluetoothDeviceName.maximumLength)
        XCTAssertNil(TroubleshootingBluetoothDeviceName(" \n\t "))
    }

    func testManualSensorStartAndTransmitterAcknowledgementProduceOneStartRow() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.sensor(.started), timestamp: referenceDate))
        fixture.store.record(.standard(
            .sensor(.detected),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.standard(
            .sensor(.stopped),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.standard(
            .sensor(.stopped),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.map(\.kind), [
            .sensor(.stopped),
            .sensor(.started)
        ])
        let report = makeReport(entries: entries)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "The sensor session stopped.",
            "A sensor session started."
        ])
    }

    func testSensorStartActivityRetainsSubmittedCode() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(
            .sensor(.startedWithCode(sensorCode: "0000")),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .sensor(.detected),
            timestamp: referenceDate.addingTimeInterval(1)
        ))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.map(\.kind), [
            .sensor(.startedWithCode(sensorCode: "0000"))
        ])

        let report = makeReport(entries: entries)
        XCTAssertEqual(
            entries.map(report.message(for:)),
            ["A sensor session started with sensor code 0000."]
        )

        let storedText = String(decoding: try Data(contentsOf: fixture.fileURL), as: UTF8.self)
        XCTAssertTrue(storedText.contains("0000"))
        XCTAssertTrue(report.reportText.contains("0000"))
    }

    func testLegacyLibre3ReceiverActivityKeepsStorageCompatibilityAndRedactsReports() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        for confirmed in [false, true] {
            fixture.store.record(.standard(.sensor(.libre3ReceiverID(
                sensorSerial: "ABC123456", receiverID: 0x12345678, confirmed: confirmed
            )), timestamp: referenceDate.addingTimeInterval(confirmed ? 1 : 0)))
        }
        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.count, 2)
        let report = makeReport(entries: entries)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "Libre 3 NFC confirmed.",
            "Libre 3 NFC attempt."
        ])
        XCTAssertFalse(report.reportText.contains("ABC123456"))
        XCTAssertFalse(report.reportText.contains("78563412"))
        let restored = TroubleshootingLogStore(fileURL: fixture.fileURL).snapshot()
        XCTAssertEqual(restored.map(\.kind), entries.map(\.kind))
    }

    func testLibre3NFCActivityStoresNoRecoveryIdentifiers() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        fixture.store.record(.standard(.sensor(.libre3NFC(confirmed: true)), timestamp: referenceDate))
        // Writes are queued. Flush this store before asking a separate reader to reopen its file.
        _ = fixture.store.snapshot()
        let restored = TroubleshootingLogStore(fileURL: fixture.fileURL, now: { self.referenceDate }).snapshot()
        XCTAssertEqual(restored.count, 1)
        let entry = try XCTUnwrap(restored.first)
        XCTAssertEqual(makeReport(entries: restored).message(for: entry), "Libre 3 NFC confirmed.")
        let storedText = String(decoding: try Data(contentsOf: fixture.fileURL), as: UTF8.self)
        XCTAssertFalse(storedText.contains("receiverID"))
        XCTAssertFalse(storedText.contains("sensorSerial"))
    }

    func testSensorLabelScanActivityRetainsDecodedInformationAndFailures() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.sensorLabelScan(.succeeded(
            source: .camera,
            sensorCode: "5937",
            lotNumber: "5336121",
            serialNumber: "821184A"
        )), timestamp: referenceDate))
        fixture.store.record(.standard(
            .sensorLabelScan(.failed(source: .photo, reason: .noValidLabel)),
            timestamp: referenceDate.addingTimeInterval(1)
        ))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries)
        XCTAssertEqual(entries.map(\.kind), [
            .sensorLabelScan(.failed(source: .photo, reason: .noValidLabel)),
            .sensorLabelScan(.succeeded(
                source: .camera,
                sensorCode: "5937",
                lotNumber: "5336121",
                serialNumber: "821184A"
            ))
        ])
        XCTAssertEqual(entries.map(report.message(for:)), [
            "Dexcom sensor label photo scan failed: no valid sensor label found.",
            "Dexcom sensor label camera scan succeeded: sensor code 5937, lot 5336121, serial 821184A."
        ])

        let storedText = String(decoding: try Data(contentsOf: fixture.fileURL), as: UTF8.self)
        let sharedText = report.reportText
        for decodedValue in ["5937", "5336121", "821184A"] {
            XCTAssertTrue(storedText.contains(decodedValue))
            XCTAssertTrue(sharedText.contains(decodedValue))
        }
    }

    func testCGMUserActionsKeepOneConnectionOutcomeWithoutRoutineRadioChurn() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .addingStarted), timestamp: referenceDate))
        // An unrelated Bluetooth peripheral must not complete a pending Add CGM action.
        fixture.store.record(.standard(.bluetooth(.connected), timestamp: referenceDate.addingTimeInterval(1)))
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .connected), timestamp: referenceDate.addingTimeInterval(2)))
        // Healthy Dexcom-style connections between readings are offered but discarded.
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .connected), timestamp: referenceDate.addingTimeInterval(3)))
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .disconnected), timestamp: referenceDate.addingTimeInterval(4)))
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .connectionRequested), timestamp: referenceDate.addingTimeInterval(5)))
        fixture.store.record(.standard(.bluetooth(.connectionFailed), timestamp: referenceDate.addingTimeInterval(6)))
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .connected), timestamp: referenceDate.addingTimeInterval(7)))
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .connected), timestamp: referenceDate.addingTimeInterval(8)))
        fixture.store.record(.standard(.cgm(source: .dexcomG6, activity: .removed), timestamp: referenceDate.addingTimeInterval(9)))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.map(\.kind), [
            .cgm(source: .dexcomG6, activity: .removed),
            .cgm(source: .dexcomG6, activity: .connected),
            .bluetooth(.connectionFailed),
            .cgm(source: .dexcomG6, activity: .connectionRequested),
            .cgm(source: .dexcomG6, activity: .disconnected),
            .cgm(source: .dexcomG6, activity: .connected),
            .cgm(source: .dexcomG6, activity: .addingStarted)
        ])

        let report = makeReport(entries: entries, usesMgDl: true)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "Dexcom G6 was removed.",
            "Dexcom G6 connected.",
            "Bluetooth could not connect and will try again.",
            "Reconnect requested for Dexcom G6.",
            "Dexcom G6 was disconnected.",
            "Dexcom G6 connected.",
            "Started adding Dexcom G6."
        ])

        // Only a whitelisted family is persisted. The setup transmitter ID is used as a selector
        // and can never enter the JSON-lines report itself.
        XCTAssertEqual(
            TroubleshootingLogSource(bluetoothPeripheralType: .DexcomType, transmitterID: "8SECRET"),
            .dexcomG6
        )
        XCTAssertEqual(
            TroubleshootingLogSource(bluetoothPeripheralType: .Libre2Type),
            .libre2
        )
        let json = String(
            decoding: try JSONEncoder.troubleshooting.encode(XCTUnwrap(entries.last)),
            as: UTF8.self
        )
        XCTAssertFalse(json.contains("8SECRET"))
    }

    func testNFCAndPairingOutcomesDescribeWhatActuallyHappened() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanStarted), timestamp: referenceDate))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanTimedOut), timestamp: referenceDate.addingTimeInterval(1)))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanStarted), timestamp: referenceDate.addingTimeInterval(2)))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanCancelled), timestamp: referenceDate.addingTimeInterval(3)))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanStarted), timestamp: referenceDate.addingTimeInterval(4)))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanFailed), timestamp: referenceDate.addingTimeInterval(5)))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanStarted), timestamp: referenceDate.addingTimeInterval(6)))
        fixture.store.record(.standard(.cgm(source: .libre2, activity: .nfcScanSucceeded), timestamp: referenceDate.addingTimeInterval(7)))
        fixture.store.record(.standard(.bluetooth(.pairingRequested), timestamp: referenceDate.addingTimeInterval(8)))
        fixture.store.record(.standard(.bluetooth(.pairingRequested), timestamp: referenceDate.addingTimeInterval(9)))
        fixture.store.record(.standard(.bluetooth(.pairingFailed), timestamp: referenceDate.addingTimeInterval(10)))
        fixture.store.record(.standard(.bluetooth(.pairingSucceeded), timestamp: referenceDate.addingTimeInterval(11)))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries, usesMgDl: true)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "The CGM transmitter paired successfully.",
            "The CGM transmitter did not complete Bluetooth pairing.",
            "The CGM transmitter requested Bluetooth pairing.",
            "The CGM transmitter requested Bluetooth pairing.",
            "Libre 2/2 Plus NFC sensor scan succeeded.",
            "Libre 2/2 Plus NFC sensor scan started.",
            "Libre 2/2 Plus NFC sensor scan failed.",
            "Libre 2/2 Plus NFC sensor scan started.",
            "Libre 2/2 Plus NFC sensor scan was cancelled.",
            "Libre 2/2 Plus NFC sensor scan started.",
            "Libre 2/2 Plus NFC sensor scan timed out.",
            "Libre 2/2 Plus NFC sensor scan started."
        ])
    }

    func testLibre2NFCSelectsTheSourceForTheBluetoothCompletion() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        let activities: [(TroubleshootingLogSource, TroubleshootingCGMActivity)] = [
            (.libre2, .addingStarted),
            (.libre2, .nfcScanStarted),
            (.libre2PlusGen2, .nfcScanSucceeded),
            (.dexcomG7, .connected),
            (.libre2Gen2, .connected),
            (.libre2Gen2, .connected)
        ]
        for (index, (source, activity)) in activities.enumerated() {
            fixture.store.record(.standard(.cgm(source: source, activity: activity),
                                          timestamp: referenceDate.addingTimeInterval(Double(index))))
        }

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .cgm(source: .libre2PlusGen2, activity: .connected),
            .cgm(source: .libre2PlusGen2, activity: .nfcScanSucceeded),
            .cgm(source: .libre2, activity: .nfcScanStarted),
            .cgm(source: .libre2, activity: .addingStarted)
        ])
    }

    func testUnsuccessfulNFCScanCannotCompleteLaterWithAnUnrelatedConnection() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(
            .cgm(source: .libre2, activity: .addingStarted),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .cgm(source: .libre2, activity: .nfcScanStarted),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.standard(
            .cgm(source: .libre2, activity: .nfcScanFailed),
            timestamp: referenceDate.addingTimeInterval(2)
        ))

        // A failed/cancelled/timed-out NFC session ends the pending Libre attempt. If another
        // transmitter connects later, that routine callback must not become "Libre connected."
        fixture.store.record(.standard(
            .cgm(source: .dexcomG7, activity: .connected),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .cgm(source: .libre2, activity: .nfcScanFailed),
            .cgm(source: .libre2, activity: .nfcScanStarted),
            .cgm(source: .libre2, activity: .addingStarted)
        ])
    }

    func testCountLimitKeepsNewestEntries() {
        let fixture = makeStore(maximumEntryCount: 3)
        defer { removeFixture(fixture.directory) }

        for offset in 0 ..< 8 {
            let timestamp = referenceDate.addingTimeInterval(TimeInterval(offset))
            fixture.store.record(.standard(.glucoseAccepted(
                mgDl: Double(100 + offset),
                source: .dexcomG6,
                measuredAt: timestamp
            ), timestamp: timestamp))
        }

        let values = fixture.store.snapshot().compactMap { entry -> Double? in
            guard case let .glucoseAccepted(mgDl, _, _, _, _) = entry.kind else { return nil }
            return mgDl
        }
        XCTAssertEqual(values, [107, 106, 105])
    }

    func testSizeLimitKeepsNewestCompleteJSONLines() throws {
        let fixture = makeStore(maximumFileSize: 700)
        defer { removeFixture(fixture.directory) }

        for offset in 0 ..< 20 {
            let timestamp = referenceDate.addingTimeInterval(TimeInterval(offset))
            fixture.store.record(.standard(.glucoseAccepted(
                mgDl: Double(100 + offset),
                source: .dexcomG6,
                measuredAt: timestamp
            ), timestamp: timestamp))
        }

        let entries = fixture.store.snapshot()
        let data = try Data(contentsOf: fixture.fileURL)
        XCTAssertLessThanOrEqual(data.count, 700)
        XCTAssertLessThan(entries.count, 20)
        XCTAssertEqual(entries.first?.kind, .glucoseAccepted(
            mgDl: 119,
            source: .dexcomG6,
            measuredAt: referenceDate.addingTimeInterval(19)
        ))
        XCTAssertNoThrow(try JSONDecoder.troubleshooting.decode(
            TroubleshootingLogEntry.self,
            from: XCTUnwrap(data.split(separator: 0x0A).first).data
        ))
    }

    func testConcurrentWritesAreSerializedWithoutLosingEntries() {
        let fixture = makeStore(maximumEntryCount: 2_000, maximumFileSize: 256 * 1_024)
        defer { removeFixture(fixture.directory) }

        DispatchQueue.concurrentPerform(iterations: 250) { index in
            fixture.store.record(.standard(.glucoseAccepted(
                mgDl: Double(index),
                source: .dexcomG6,
                measuredAt: referenceDate
            ), timestamp: referenceDate))
        }

        XCTAssertEqual(fixture.store.snapshot().count, 250)
    }

    func testEveryAcceptedReadingIsRetainedWithoutTimeSuppression() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        for minute in 0 ..< 30 {
            let timestamp = referenceDate.addingTimeInterval(TimeInterval(minute * 60))
            fixture.store.record(.standard(.glucoseAccepted(
                mgDl: Double(100 + minute),
                source: .nightscout,
                measuredAt: timestamp
            ), timestamp: timestamp))
        }

        XCTAssertEqual(fixture.store.snapshot().count, 30)
    }

    func testIndividualGlucoseChangesAndDeletionsAreRetainedAndUseMeasurementTime() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let measurementTime = referenceDate.addingTimeInterval(-10 * 60)

        // A reading can be changed and then deleted. Both explicit user actions remain useful and
        // must not be collapsed merely because they refer to the same measurement timestamp.
        fixture.store.record(.standard(
            .glucoseManagement(.changed(
                previousMgDl: 90,
                updatedMgDl: 108,
                measuredAt: measurementTime
            )),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .glucoseManagement(.deleted(mgDl: 108, measuredAt: measurementTime)),
            timestamp: referenceDate.addingTimeInterval(60)
        ))

        let entries = fixture.store.snapshot()
        let mgDlReport = makeReport(entries: entries, usesMgDl: true)
        let mmolReport = makeReport(entries: entries, usesMgDl: false)

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map(mgDlReport.message(for:)), [
            "Reading deleted: 108 mg/dL at 07:50:00.",
            "Reading changed from 90 mg/dL to 108 mg/dL at 07:50:00."
        ])
        XCTAssertEqual(entries.map(mmolReport.message(for:)), [
            "Reading deleted: 6.0 mmol/L at 07:50:00.",
            "Reading changed from 5.0 mmol/L to 6.0 mmol/L at 07:50:00."
        ])

        // The persistence boundary accepts only values and a Date. It cannot absorb a Core Data
        // object ID, a Nightscout identifier or arbitrary developer-trace text.
        let encoded = try entries.map { try JSONEncoder.troubleshooting.encode($0) }
        for data in encoded {
            let json = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(json.contains("private-reading-id"))
            XCTAssertFalse(json.contains("https://example.com"))
        }
    }

    func testNovoPenActivityRetainsScanCountsAndBoundedConfigurationDetails() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let pen = NovoPenRegistration(kind: .bolus, model: .echoPlus, colour: .red, insulinName: "Fiasp")
        let identity = TroubleshootingNovoPenIdentity(serial: "ATHDHA\n", pen: pen)
        let activities: [TroubleshootingNovoPenActivity] = [
            .added(identity, kind: .bolus),
            .scan(model: .echoPlus, kind: .bolus, completed: true, imported: 2, purgeShots: 0),
            .insulinChanged(identity, previous: .init("Novo\nRapid"), current: .init("Fiasp")),
            .typeChanged(identity, kind: .basal),
            .forgotten(identity)
        ]

        for (index, activity) in activities.enumerated() {
            fixture.store.record(.standard(.novoPen(activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
        }

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "NovoPen Echo Plus (ATHDHA/Red): Forgotten",
            "NovoPen Echo Plus (ATHDHA/Red): Now logs Basal",
            "NovoPen (ATHDHA): Insulin Novo Rapid → Fiasp",
            "NovoPen Echo Plus (Bolus): NFC Scan Successful\n2 new boluses imported\n0 purge shots ignored",
            "NovoPen Echo Plus (ATHDHA/Red): Added for Bolus"
        ])
        XCTAssertEqual(TroubleshootingNovoPenInsulinName(String(repeating: "A", count: 40))?.value.count, 24)
        for entry in entries {
            let encoded = try JSONEncoder.troubleshooting.encode(entry)
            XCTAssertEqual(try JSONDecoder.troubleshooting.decode(TroubleshootingLogEntry.self, from: encoded), entry)
        }
    }

    func testTreatmentActionsRetainOnlyTypeAndTreatmentTime() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let treatmentTime = referenceDate.addingTimeInterval(-10 * 60)

        fixture.store.record(.standard(
            .treatment(.added(kind: .insulin, treatmentAt: treatmentTime)),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .treatment(.edited(kind: .carbohydrates, treatmentAt: treatmentTime)),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.standard(
            .treatment(.deleted(kind: .note, treatmentAt: treatmentTime)),
            timestamp: referenceDate.addingTimeInterval(2)
        ))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries, usesMgDl: true)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "Note treatment deleted at 07:50:00.",
            "Carbohydrate treatment edited at 07:50:00.",
            "Insulin treatment added at 07:50:00."
        ])

        // The typed payload has no field capable of storing dose, carbohydrate amount, free-form
        // notes, entered-by names or Nightscout identifiers.
        let json = try entries.map {
            String(decoding: try JSONEncoder.troubleshooting.encode($0), as: UTF8.self)
        }.joined(separator: "\n")
        XCTAssertFalse(json.contains("private note"))
        XCTAssertFalse(json.contains("enteredBy"))
        XCTAssertFalse(json.contains("nightscout"))
        XCTAssertFalse(json.contains("dose"))
    }

    func testEveryHeartbeatIsRetainedWithoutSuppression() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        for offset in 0 ..< 12 {
            fixture.store.record(.standard(
                .heartbeatReceived,
                timestamp: referenceDate.addingTimeInterval(TimeInterval(offset * 30))
            ))
        }

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), Array(repeating: .heartbeatReceived, count: 12))
    }

    func testAuthenticationMilestonesRemainUsefulWithoutRepeatingSessionChecks() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.follower(source: .careLink, activity: .loginStarted), timestamp: referenceDate))
        fixture.store.record(.standard(.follower(source: .careLink, activity: .loginStarted), timestamp: referenceDate.addingTimeInterval(1)))
        fixture.store.record(.standard(.follower(source: .careLink, activity: .loginSucceeded), timestamp: referenceDate.addingTimeInterval(2)))
        fixture.store.record(.detailed(.follower(source: .careLink, activity: .loginSucceeded), timestamp: referenceDate.addingTimeInterval(3)))
        fixture.store.record(.standard(.follower(source: .careLink, activity: .loggedOut), timestamp: referenceDate.addingTimeInterval(4)))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .follower(source: .careLink, activity: .loggedOut),
            .follower(source: .careLink, activity: .loginSucceeded),
            .follower(source: .careLink, activity: .loginStarted)
        ])
    }

    func testRoutineFollowerPollingDoesNotEnterTheUsefulHistory() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        for offset in 0 ..< 20 {
            let timestamp = referenceDate.addingTimeInterval(TimeInterval(offset * 15))
            fixture.store.record(.detailed(
                .follower(source: .nightscout, activity: .downloadStarted),
                timestamp: timestamp
            ))
            fixture.store.record(.standard(
                .follower(source: .nightscout, activity: .downloadSucceeded(readingCount: 1)),
                timestamp: timestamp
            ))
        }

        XCTAssertTrue(fixture.store.snapshot().isEmpty)
    }

    func testReloadRemovesPreviouslyPersistedRoutinePolling() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)

        // Simulate a file written by the first implementation, before routine successful polls were
        // suppressed. Reload must migrate it in place so the user does not need to wait 24 hours for
        // the unhelpful "returned 1 reading" rows to age out.
        let oldEntries = [
            TroubleshootingLogEntry.standard(
                .follower(source: .nightscout, activity: .downloadSucceeded(readingCount: 1)),
                timestamp: referenceDate.addingTimeInterval(-15)
            ),
            TroubleshootingLogEntry.standard(
                .glucoseAccepted(mgDl: 95, source: .nightscout, measuredAt: referenceDate),
                timestamp: referenceDate
            )
        ]
        let oldLines = try oldEntries.map {
            String(decoding: try JSONEncoder.troubleshooting.encode($0), as: UTF8.self)
        }
        // Reproduce the legacy writer exactly: each newline was followed by a null byte. The next
        // JSON record therefore began with null padding when the file was split into lines.
        let oldFile = Data((oldLines.joined(separator: "\n\0") + "\n\0").utf8)
        try oldFile.write(to: fixture.fileURL)
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL).split(separator: 0x0A).count, 3)

        XCTAssertEqual(
            fixture.store.snapshot().map(\.kind),
            [.glucoseAccepted(mgDl: 95, source: .nightscout, measuredAt: referenceDate)]
        )
        let repairedFile = try Data(contentsOf: fixture.fileURL)
        XCTAssertEqual(repairedFile.split(separator: 0x0A).count, 1)
        XCTAssertFalse(repairedFile.contains(0))
    }

    func testReloadPreservesMultipleCompleteRecords() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.app(.started), timestamp: referenceDate.addingTimeInterval(-1)))
        fixture.store.record(.standard(
            .glucoseAccepted(mgDl: 101, source: .dexcomG6, measuredAt: referenceDate),
            timestamp: referenceDate
        ))
        XCTAssertEqual(fixture.store.snapshot().count, 2)

        let reloadedStore = TroubleshootingLogStore(fileURL: fixture.fileURL, now: { self.referenceDate })
        XCTAssertEqual(reloadedStore.snapshot().map(\.kind), [
            .glucoseAccepted(mgDl: 101, source: .dexcomG6, measuredAt: referenceDate),
            .app(.started)
        ])
    }

    func testFollowerProblemIsCollapsedAndFollowedByOneRecovery() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(
            .follower(source: .nightscout, activity: .downloadFailed),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .follower(source: .nightscout, activity: .downloadFailed),
            timestamp: referenceDate.addingTimeInterval(15)
        ))
        fixture.store.record(.standard(
            .follower(source: .nightscout, activity: .downloadSucceeded(readingCount: 1)),
            timestamp: referenceDate.addingTimeInterval(30)
        ))
        fixture.store.record(.standard(
            .follower(source: .nightscout, activity: .downloadSucceeded(readingCount: 1)),
            timestamp: referenceDate.addingTimeInterval(45)
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .follower(source: .nightscout, activity: .recovered),
            .follower(source: .nightscout, activity: .downloadFailed)
        ])
    }

    func testAcceptedFollowerReadingProvesRecoveryWithoutUsingItsMeasurementTimeForOrdering() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let measurementTime = referenceDate.addingTimeInterval(60)
        let recordedTime = referenceDate.addingTimeInterval(120)

        fixture.store.record(.standard(
            .follower(source: .nightscout, activity: .downloadFailed),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .glucoseAccepted(mgDl: 123, source: .nightscout, measuredAt: measurementTime),
            timestamp: recordedTime
        ))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.map(\.kind), [
            .glucoseAccepted(mgDl: 123, source: .nightscout, measuredAt: measurementTime),
            .follower(source: .nightscout, activity: .recovered),
            .follower(source: .nightscout, activity: .downloadFailed)
        ])
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(entries[0].timestamp, recordedTime)
    }

    func testReloadRepairsDuplicatePersistedIDsWithoutDiscardingEitherFact() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)

        // Version 7.0 could derive a recovery and retain its accepted glucose while giving both rows
        // the incoming event's UUID. Reproduce that file so opening Activity Log proves it repairs
        // existing histories as well as preventing new duplicate identities.
        let duplicateID = UUID()
        let failure = TroubleshootingLogEntry.standard(
            .follower(source: .nightscout, activity: .downloadFailed),
            timestamp: referenceDate.addingTimeInterval(-1)
        )
        let recovery = TroubleshootingLogEntry(
            id: duplicateID,
            timestamp: referenceDate,
            level: .standard,
            kind: .follower(source: .nightscout, activity: .recovered)
        )
        let glucose = TroubleshootingLogEntry(
            id: duplicateID,
            timestamp: referenceDate,
            level: .standard,
            kind: .glucoseAccepted(mgDl: 123, source: .nightscout, measuredAt: referenceDate)
        )
        let oldFile = try [failure, recovery, glucose].reduce(into: Data()) { data, entry in
            data.append(try JSONEncoder.troubleshooting.encode(entry))
            data.append(UInt8(0x0A))
        }
        try oldFile.write(to: fixture.fileURL)

        let repairedEntries = fixture.store.snapshot()
        XCTAssertEqual(repairedEntries.count, 3)
        XCTAssertEqual(Set(repairedEntries.map(\.id)).count, 3)

        let reloadedStore = TroubleshootingLogStore(fileURL: fixture.fileURL, now: { self.referenceDate })
        let reloadedEntries = reloadedStore.snapshot()
        XCTAssertEqual(reloadedEntries.map(\.id), repairedEntries.map(\.id))
        XCTAssertEqual(reloadedEntries.map(\.kind), repairedEntries.map(\.kind))
    }

    func testIntegrationKeepsHourlySuccessAndImmediateFailureRecovery() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .healthKit, activity: .succeeded(itemCount: 1)),
            timestamp: referenceDate
        ))
        fixture.store.record(.detailed(
            .integration(name: .healthKit, activity: .failed),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.detailed(
            .integration(name: .healthKit, activity: .failed),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.detailed(
            .integration(name: .healthKit, activity: .succeeded(itemCount: 1)),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .integration(name: .healthKit, activity: .recovered),
            .integration(name: .healthKit, activity: .failed),
            .integration(name: .healthKit, activity: .succeeded(itemCount: 1))
        ])
    }

    func testDexcomShareUsesHourlyUpdatesAndKeepsUploadFailureAcrossAccountVerification() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let kinds: [TroubleshootingLogKind] = [
            .configuration(.dexcomShareUploadChanged(enabled: true)),
            .integration(name: .dexcomShareUpload, activity: .succeeded(itemCount: 1)),
            .integration(name: .dexcomShareUpload, activity: .succeeded(itemCount: 1)),
            .integration(name: .dexcomShareUpload, activity: .succeeded(itemCount: 1)),
            .integration(name: .dexcomShareUpload, activity: .failed),
            .integration(name: .dexcomShareUpload, activity: .failed),
            .integration(name: .dexcomShareUploadAccount, activity: .succeeded(itemCount: nil)),
            .integration(name: .dexcomShareUpload, activity: .succeeded(itemCount: 1)),
            .configuration(.dexcomShareUploadChanged(enabled: false))
        ]
        let times: [TimeInterval] = [0, 1, 300, 3601, 3602, 3603, 3604, 3605, 3606]
        for (kind, offset) in zip(kinds, times) {
            fixture.store.record(.standard(kind, timestamp: referenceDate.addingTimeInterval(offset)))
        }
        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            kinds[8], .integration(name: .dexcomShareUpload, activity: .recovered), kinds[6], kinds[4], kinds[3], kinds[1], kinds[0]
        ])
    }

    func testRoutineIntegrationSuccessIsLimitedToOnePerHour() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .calendar, activity: .succeeded(itemCount: 1)),
            timestamp: referenceDate
        ))
        fixture.store.record(.detailed(
            .integration(name: .calendar, activity: .succeeded(itemCount: 2)),
            timestamp: referenceDate.addingTimeInterval(30 * 60)
        ))
        fixture.store.record(.detailed(
            .integration(name: .calendar, activity: .succeeded(itemCount: 3)),
            timestamp: referenceDate.addingTimeInterval(60 * 60)
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .integration(name: .calendar, activity: .succeeded(itemCount: 3)),
            .integration(name: .calendar, activity: .succeeded(itemCount: 1))
        ])
    }

    func testAppleWatchFailureIsRetainedWithoutRoutineSuccessNoise() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .watch, activity: .failed),
            timestamp: referenceDate
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .integration(name: .watch, activity: .failed)
        ])
    }

    func testAppleHealthPermissionMessageExplainsEnabledState() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .healthKit, activity: .permissionDenied),
            timestamp: referenceDate
        ))

        let entry = try XCTUnwrap(fixture.store.snapshot().first)
        XCTAssertEqual(
            makeReport(entries: [entry]).message(for: entry),
            "Apple Health is enabled, but permission has not been granted."
        )
    }

    func testContactImageSuccessHasCustomerFacingMessage() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .contactImage, activity: .succeeded(itemCount: nil)),
            timestamp: referenceDate
        ))

        let entry = try XCTUnwrap(fixture.store.snapshot().first)
        XCTAssertEqual(makeReport(entries: [entry]).message(for: entry), "Contact Image updated successfully.")
    }

    func testReadingUsesRecordingTimeForOrderAndShowsMeasurementTimeInMessage() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let measurementTime = referenceDate.addingTimeInterval(-10 * 60)
        let loginTime = referenceDate.addingTimeInterval(-2)
        let recordedTime = referenceDate
        fixture.store.record(.standard(
            .follower(source: .careLink, activity: .loginSucceeded),
            timestamp: loginTime
        ))
        fixture.store.record(.standard(
            .glucoseAccepted(mgDl: 75, source: .careLink, measuredAt: measurementTime),
            timestamp: recordedTime
        ))

        let entries = fixture.store.snapshot()
        let report = makeReport(entries: entries, timeZone: .gmt)

        XCTAssertEqual(entries[0].timestamp, recordedTime)
        XCTAssertEqual(
            report.message(for: entries[0]),
            "New reading: 75 at 07:50:00."
        )
        XCTAssertTrue(report.reportText.contains(
            "08:00:00  New reading: 75 at 07:50:00."
        ))
        let readingRange = try XCTUnwrap(report.reportText.range(of: "New reading:"))
        let loginRange = try XCTUnwrap(report.reportText.range(of: "CareLink signed in successfully."))
        XCTAssertLessThan(readingRange.lowerBound, loginRange.lowerBound)
    }

    func testNightscoutBackfillSummaryIsRetainedBecauseItExplainsHistoricalReadings() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .nightscoutBackfill, activity: .started),
            timestamp: referenceDate
        ))
        fixture.store.record(.detailed(
            .integration(name: .nightscoutBackfill, activity: .succeeded(itemCount: 14)),
            timestamp: referenceDate.addingTimeInterval(1)
        ))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.map(\.kind), [
            .integration(name: .nightscoutBackfill, activity: .succeeded(itemCount: 14))
        ])
        XCTAssertEqual(
            makeReport(entries: entries).message(for: try XCTUnwrap(entries.first)),
            "Nightscout restored 14 missing glucose readings."
        )
    }

    func testNoOpNightscoutBackfillRemovesItsRoutineBookends() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)

        // Write the pair directly to reproduce a history created by the earlier policy. Reloading
        // must clean existing user files, not merely avoid adding noisy pairs in future sessions.
        let oldEntries = [
            TroubleshootingLogEntry.detailed(
                .integration(name: .nightscoutBackfill, activity: .started),
                timestamp: referenceDate
            ),
            TroubleshootingLogEntry.detailed(
                .integration(name: .nightscoutBackfill, activity: .noData),
                timestamp: referenceDate.addingTimeInterval(1)
            )
        ]
        let oldFile = try oldEntries.reduce(into: Data()) { data, entry in
            data.append(try JSONEncoder.troubleshooting.encode(entry))
            data.append(UInt8(0x0A))
        }
        try oldFile.write(to: fixture.fileURL)

        XCTAssertTrue(fixture.store.snapshot().isEmpty)
        XCTAssertTrue(try Data(contentsOf: fixture.fileURL).isEmpty)
    }

    func testNightscoutBackfillFailureAndRecoveryRemainWithoutRoutineBookends() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.detailed(
            .integration(name: .nightscoutBackfill, activity: .started),
            timestamp: referenceDate
        ))
        fixture.store.record(.detailed(
            .integration(name: .nightscoutBackfill, activity: .failed),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.detailed(
            .integration(name: .nightscoutBackfill, activity: .started),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.detailed(
            .integration(name: .nightscoutBackfill, activity: .noData),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .integration(name: .nightscoutBackfill, activity: .recovered),
            .integration(name: .nightscoutBackfill, activity: .failed)
        ])
        let entries = fixture.store.snapshot()
        XCTAssertEqual(makeReport(entries: entries).message(for: entries[0]), "Nightscout can check for missing readings again.")
        XCTAssertEqual(makeReport(entries: entries).message(for: entries[1]), "Nightscout could not check for missing readings.")
    }

    func testRepeatedAlertEvaluationKeepsOnlyMeaningfulStateChanges() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .scheduled(minutes: 10)
        ), timestamp: referenceDate))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .scheduled(minutes: 9)
        ), timestamp: referenceDate.addingTimeInterval(60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .raised
        ), timestamp: referenceDate.addingTimeInterval(10 * 60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .raised
        ), timestamp: referenceDate.addingTimeInterval(11 * 60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .snoozed(minutes: 15)
        ), timestamp: referenceDate.addingTimeInterval(12 * 60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .notificationDismissed
        ), timestamp: referenceDate.addingTimeInterval(13 * 60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .preSnoozed(minutes: 30)
        ), timestamp: referenceDate.addingTimeInterval(14 * 60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .suppressedBySnooze
        ), timestamp: referenceDate.addingTimeInterval(15 * 60)))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .suppressedBySnooze
        ), timestamp: referenceDate.addingTimeInterval(16 * 60)))

        XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .suppressedBySnooze),
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .preSnoozed(minutes: 30)),
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .notificationDismissed),
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .snoozed(minutes: 15)),
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .raised),
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .scheduled(minutes: 10))
        ])

        let suppressedEntry = fixture.store.snapshot()[0]
        XCTAssertEqual(
            makeReport(entries: [suppressedEntry]).message(for: suppressedEntry),
            "High alert condition was met, but the alert was pre-snoozed."
        )

        let report = makeReport(entries: fixture.store.snapshot())
        XCTAssertEqual(report.message(for: fixture.store.snapshot()[1]), "High alert was pre-snoozed for 30 minutes.")
        XCTAssertEqual(report.message(for: fixture.store.snapshot()[2]), "High alert notification was dismissed.")
        XCTAssertEqual(report.message(for: fixture.store.snapshot()[3]), "High alert was snoozed for 15 minutes.")
    }

    func testNotificationPermissionProblemIsRecordedOnceForAllAlerts() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.high.rawValue,
            activity: .notificationsDenied
        ), timestamp: referenceDate))
        fixture.store.record(.standard(.alert(
            kindRawValue: AlertKind.low.rawValue,
            activity: .notificationsDenied
        ), timestamp: referenceDate.addingTimeInterval(1)))

        XCTAssertEqual(fixture.store.snapshot().count, 1)
        XCTAssertEqual(
            fixture.store.snapshot().first?.kind,
            .alert(kindRawValue: AlertKind.high.rawValue, activity: .notificationsDenied)
        )
    }

    func testReloadIgnoresAndRepairsMalformedFinalRecord() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(.app(.started), timestamp: referenceDate))
        XCTAssertEqual(fixture.store.snapshot().count, 1)

        let handle = try FileHandle(forWritingTo: fixture.fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"incomplete":true"#.utf8))

        let reloadedStore = TroubleshootingLogStore(fileURL: fixture.fileURL, now: { self.referenceDate })
        XCTAssertEqual(reloadedStore.snapshot().map(\.kind), [.app(.started)])

        let repairedData = try Data(contentsOf: fixture.fileURL)
        XCTAssertFalse(String(decoding: repairedData, as: UTF8.self).contains("incomplete"))
    }

    func testStorageFailureLeavesCurrentSessionSnapshotAvailable() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TroubleshootingLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { removeFixture(directory) }

        // A directory cannot be opened as the JSON-lines file. The store deliberately keeps its
        // in-memory snapshot useful and never lets this failure affect the caller of `trace`.
        let store = TroubleshootingLogStore(fileURL: directory, now: { self.referenceDate })
        store.record(.standard(.app(.started), timestamp: referenceDate))

        XCTAssertEqual(store.snapshot().map(\.kind), [.app(.started)])
    }

    func testStorageRecoveryRewritesEntriesRetainedDuringFailure() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TroubleshootingLogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
        defer { removeFixture(fileURL) }

        // Using a directory as the file forces the first append to fail while the in-memory record
        // remains available. Replacing it with a writable file simulates storage becoming available.
        let store = TroubleshootingLogStore(fileURL: fileURL, now: { self.referenceDate })
        store.record(.standard(.app(.started), timestamp: referenceDate))
        XCTAssertEqual(store.snapshot().map(\.kind), [.app(.started)])

        try FileManager.default.removeItem(at: fileURL)
        try Data().write(to: fileURL, options: .atomic)
        store.record(.standard(.app(.terminated), timestamp: referenceDate.addingTimeInterval(1)))
        XCTAssertEqual(store.snapshot().map(\.kind), [.app(.terminated), .app(.started)])

        let reloadedStore = TroubleshootingLogStore(fileURL: fileURL, now: { self.referenceDate })
        XCTAssertEqual(reloadedStore.snapshot().map(\.kind), [.app(.terminated), .app(.started)])
    }

    @MainActor
    func testActivityLogReloadDoesNotBlockMainWhileStoreIsBusy() async throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let gate = DispatchGroup()
        gate.enter()
        let enteredStore = expectation(description: "Store is busy on its own queue")
        enteredStore.assertForOverFulfill = false
        let referenceDate = referenceDate
        let store = TroubleshootingLogStore(fileURL: fixture.fileURL, now: {
            enteredStore.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return referenceDate
        })
        store.record(.standard(.app(.started), timestamp: referenceDate))
        await fulfillment(of: [enteredStore], timeout: 2)

        let start = Date()
        let appInfo = appInfo
        let model = TroubleshootingLogViewModel(store: store, appInfoProvider: { appInfo })
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertNil(model.reportText)
        // Repeated appearances and live updates must coalesce while the snapshot is waiting.
        model.reload()
        model.reload()
        let exported = expectation(description: "Complete report published after store unblocks")
        let observation = model.$reportText.compactMap { $0 }.first().sink { text in
            XCTAssertTrue(text.contains("App started."))
            exported.fulfill()
        }
        gate.leave()
        await fulfillment(of: [exported], timeout: 5)
        XCTAssertEqual(model.report.entries.map(\.kind), [.app(.started)])
        XCTAssertEqual(model.reportText, model.report.reportText)
        observation.cancel()
    }

    func testMaximumOvernightReportKeepsEveryReadingAndFormatsWithinWatchdogBudget() {
        let entries = (0..<TroubleshootingLogStore.maximumEntryCount).map { index in
            let date = referenceDate.addingTimeInterval(-Double(index) * 15)
            return TroubleshootingLogEntry.standard(
                .glucoseAccepted(mgDl: 123, source: .libre2EU, measuredAt: date), timestamp: date
            )
        }
        let report = makeReport(entries: entries)
        let start = Date()
        let text = report.reportText
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(text.components(separatedBy: "New reading:").count - 1, entries.count)
        XCTAssertTrue(text.contains("App Name: xDrip4iOS"))
        // A generous regression guard for a simulator. Export also runs away from main, but it
        // should not spend the scene watchdog's entire allowance constructing ICU formatters.
        XCTAssertLessThan(elapsed, 5)
        print("Maximum Activity Log export: \(entries.count) entries in \(elapsed) seconds")
    }

    func testReportAlwaysIncludesEveryRetainedEntryAndCompleteExportHeader() {
        let entries = [
            TroubleshootingLogEntry.standard(.app(.started), timestamp: referenceDate),
            TroubleshootingLogEntry.detailed(
                .integration(name: .healthKit, activity: .failed),
                timestamp: referenceDate.addingTimeInterval(-1)
            )
        ]

        let report = makeReport(entries: entries)

        XCTAssertEqual(report.entries.count, 2)
        XCTAssertTrue(report.reportText.contains("App started."))
        XCTAssertTrue(report.reportText.contains("Apple Health could not complete"))
        XCTAssertEqual(report.headerLines.first, "xdripswift Troubleshooting Log")
        XCTAssertFalse(report.headerLines.contains(where: { $0.hasPrefix("Project:") }))
        XCTAssertTrue(report.headerLines.contains("App Name: xDrip4iOS"))
        XCTAssertTrue(report.headerLines.contains("Version: 7.2.1"))
        XCTAssertTrue(report.headerLines.contains("Mode: Follower (Nightscout)"))
        XCTAssertTrue(report.headerLines.contains("Dexcom Bluetooth channel: Mobile App"))
        XCTAssertTrue(report.headerLines.contains("Dexcom connection mode: Co-existence"))
        XCTAssertTrue(report.headerLines.contains("Dexcom G7-family sensor code: 1234"))
        XCTAssertTrue(report.headerLines.contains("Dexcom battery: Yellow, Voltage A 2880 mV, Voltage B 2750 mV"))
        XCTAssertFalse(report.headerLines.contains(where: { $0.hasPrefix("Data source:") }))
        XCTAssertTrue(report.headerLines.contains("Background keep-alive: Normal"))
        XCTAssertTrue(report.headerLines.contains("BG adjustment: None"))
        XCTAssertTrue(report.headerLines.contains("Smoothing: None"))
        XCTAssertTrue(report.headerLines.contains("5-minute readings: Disabled"))
        XCTAssertTrue(report.headerLines.contains("Apple Health: Enabled"))
        XCTAssertFalse(report.reportText.contains("Log period:"))
        XCTAssertFalse(report.reportText.contains("This report includes glucose values."))
        XCTAssertFalse(report.reportText.contains("Detailed information:"))
    }

    func testCurrentExportHeaderDescribesProcessingAndFiveMinuteApplicability() {
        let suiteName = "TroubleshootingLogTests.Processing.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Unable to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.isMaster = true
        defaults.activeSensorDescription = "Dexcom G6"
        defaults.enableAdjustment = true
        defaults.enableSmoothing = true
        defaults.bgSmoothingAlgorithm = .kalman
        defaults.bgSmoothingStrength = 2
        defaults.bgSmoothingPeriodInMinutes = 30
        defaults.useFiveMinuteReadings = true

        let fixedCadenceInfo = TroubleshootingLogAppInfo.current(defaults: defaults)
        XCTAssertTrue(fixedCadenceInfo.processingLines.contains("BG adjustment: Enabled"))
        XCTAssertTrue(fixedCadenceInfo.processingLines.contains("Smoothing: Kalman, strength 2, 30-minute period"))
        XCTAssertTrue(fixedCadenceInfo.processingLines.contains("5-minute readings: n/a"))

        defaults.activeSensorDescription = "MiaoMiao"
        let fasterSourceInfo = TroubleshootingLogAppInfo.current(defaults: defaults)
        XCTAssertTrue(fasterSourceInfo.processingLines.contains("5-minute readings: Enabled"))

        // A variable provider such as Nightscout must use measured cadence, not its source name.
        // Passing `false` mirrors a recent five-minute history from the production cadence detector.
        defaults.isMaster = false
        defaults.followerDataSourceType = .nightscout
        let fiveMinuteNightscoutInfo = TroubleshootingLogAppInfo.current(
            defaults: defaults,
            currentSourceCanUseFiveMinuteReadings: false
        )
        XCTAssertTrue(fiveMinuteNightscoutInfo.processingLines.contains("5-minute readings: n/a"))
    }

    func testDexcomHeaderContextConvertsBatteryValuesAndNamesConnectionMode() {
        let context = TroubleshootingDexcomContext(
            useOtherApp: false,
            bluetoothChannel: .smartWatch,
            sensorCode: "6772",
            voltageA: 288,
            voltageB: 267,
            batteryFamily: .g7
        )

        XCTAssertEqual(context.connectionMode, .primary)
        XCTAssertEqual(context.bluetoothChannel, .smartWatch)
        XCTAssertEqual(context.sensorCode, "6772")
        XCTAssertEqual(context.batteryDescription, "Green, Voltage A 2880 mV, Voltage B 2670 mV")

        let waitingContext = TroubleshootingDexcomContext(
            useOtherApp: true,
            bluetoothChannel: .mobileApp,
            sensorCode: nil,
            voltageA: 0,
            voltageB: 0,
            batteryFamily: .g5
        )
        XCTAssertEqual(waitingContext.connectionMode, .coexistence)
        XCTAssertEqual(waitingContext.batteryDescription, "Waiting for data")
    }

    func testReportUsesEnglishLocalDatesAndRequestedGlucoseUnit() {
        let entry = TroubleshootingLogEntry.standard(
            .glucoseAccepted(mgDl: 180, source: .dexcomG6, measuredAt: referenceDate),
            timestamp: referenceDate
        )
        let timeZone = TimeZone(secondsFromGMT: 3_600)!

        let mgDlReport = makeReport(entries: [entry], usesMgDl: true, timeZone: timeZone)
        let mmolReport = makeReport(entries: [entry], usesMgDl: false, timeZone: timeZone)

        XCTAssertTrue(mgDlReport.reportText.contains("New reading: 180 at"))
        XCTAssertTrue(mmolReport.reportText.contains("New reading: 10.0 at"))
        XCTAssertTrue(mgDlReport.reportText.contains("New reading: 180 at 09:00:00."))
        XCTAssertTrue(mgDlReport.reportText.contains("Friday, 15 January 2027"))
    }

    func testReadingShowsOriginalOnlyWhenDifferentAtDisplayPrecision() {
        let cases: [(Double, Double, Bool, String)] = [
            (58, 60, false, "3.2 (orig: 3.3)"),
            (112, 117, true, "112 (orig: 117)"),
            (58, 58.1, false, "3.2"),
            (112.1, 112.2, true, "112"),
            (112, 112, true, "112")
        ]
        for (finalValue, originalValue, usesMgDl, expected) in cases {
            let entry = TroubleshootingLogEntry.standard(
                .glucoseAccepted(mgDl: finalValue, source: .dexcomG6, measuredAt: referenceDate, originalMgDl: originalValue),
                timestamp: referenceDate
            )
            let report = makeReport(entries: [entry], usesMgDl: usesMgDl, timeZone: TimeZone(secondsFromGMT: 3_600)!)
            XCTAssertEqual(report.message(for: entry), "New reading: \(expected) at 09:00:00.")
        }
    }

    func testG7BackfillIsLabeledWithSeparateMeasurementAndAcceptanceTimes() throws {
        let entry = TroubleshootingLogEntry.standard(
            .glucoseAccepted(mgDl: 112, source: .dexcomG7, measuredAt: referenceDate, isBackfill: true),
            timestamp: referenceDate.addingTimeInterval(600)
        )
        let stored = try JSONDecoder().decode(TroubleshootingLogEntry.self, from: JSONEncoder().encode(entry))
        let report = makeReport(entries: [stored], usesMgDl: true, timeZone: TimeZone(secondsFromGMT: 3_600)!)

        XCTAssertEqual(stored, entry)
        XCTAssertEqual(report.message(for: stored), "Backfilled reading: 112 at 09:00:00.")
        XCTAssertTrue(report.reportText.contains("09:10:00"))
    }

    func testReadingOriginalValueRoundTripsAndOlderEntriesStillDecode() throws {
        let kind = TroubleshootingLogKind.glucoseAccepted(
            mgDl: 112, source: .dexcomG6, measuredAt: referenceDate, originalMgDl: 117
        )
        let encoded = try JSONEncoder().encode(kind)
        XCTAssertEqual(try JSONDecoder().decode(TroubleshootingLogKind.self, from: encoded), kind)

        // Reproduce the persisted payload before the optional original value was introduced.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var payload = try XCTUnwrap(object["glucoseAccepted"] as? [String: Any])
        payload.removeValue(forKey: "originalMgDl")
        object["glucoseAccepted"] = payload
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(
            try JSONDecoder().decode(TroubleshootingLogKind.self, from: legacyData),
            .glucoseAccepted(mgDl: 112, source: .dexcomG6, measuredAt: referenceDate)
        )
    }

    func testDirectReadingSourceUsesOnlyWhitelistedCGMDescriptions() {
        XCTAssertEqual(
            TroubleshootingLogSource(
                directTransmitterType: .dexcom,
                detailedDescription: "Dexcom G6"
            ),
            .dexcomG6
        )
        XCTAssertEqual(
            TroubleshootingLogSource(
                directTransmitterType: .dexcomG7,
                detailedDescription: "Dexcom ONE+"
            ),
            .dexcomOnePlus
        )
        XCTAssertEqual(
            TroubleshootingLogSource(
                directTransmitterType: .Libre2,
                detailedDescription: "Libre 2 Plus EU"
            ),
            .libre2PlusEU
        )

        // An arbitrary string must never become persisted or shareable. Fall back to the safe broad
        // transmitter family instead of accepting text across the consumer-log privacy boundary.
        XCTAssertEqual(
            TroubleshootingLogSource(
                directTransmitterType: .dexcom,
                detailedDescription: "Dexcom G6 - transmitter 8ABC12"
            ),
            .dexcom
        )
    }

    func testObsoleteGenericDirectSensorRowIsIgnoredAndRemoved() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)

        let currentEntry = TroubleshootingLogEntry.standard(
            .glucoseAccepted(mgDl: 93, source: .dexcomG6, measuredAt: referenceDate),
            timestamp: referenceDate
        )
        let currentJSON = String(
            decoding: try JSONEncoder.troubleshooting.encode(currentEntry),
            as: UTF8.self
        )
        let obsoleteJSON = currentJSON.replacingOccurrences(of: "dexcomG6", with: "directSensor")
        try Data((obsoleteJSON + "\n").utf8).write(to: fixture.fileURL)

        // The obsolete source is not part of the typed model. Loading treats that complete row like
        // any unsupported record, omits it from the snapshot, and repairs the file immediately.
        XCTAssertTrue(fixture.store.snapshot().isEmpty)
        XCTAssertTrue(try Data(contentsOf: fixture.fileURL).isEmpty)
    }

    func testTypedRecordsCannotPersistPrivateDeveloperTraceArguments() throws {
        let privateTraceArgument = "https://user:secret@example.com/device/serial-123"
        let entry = TroubleshootingLogEntry.standard(.follower(
            source: .nightscout,
            activity: .downloadFailed
        ), timestamp: referenceDate)

        let encoded = try JSONEncoder.troubleshooting.encode(entry)
        let report = makeReport(entries: [entry]).reportText

        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(privateTraceArgument))
        XCTAssertFalse(report.contains(privateTraceArgument))
        XCTAssertEqual(
            TroubleshootingLogReportBuilder(
                entries: [entry],
                usesMgDl: true,
                appInfo: appInfo,
                generatedAt: referenceDate,
                timeZone: .gmt
            ).message(for: entry),
            "Nightscout could not retrieve glucose information."
        )
    }

    func testConfigurationMessagesContainOnlyControlledValues() throws {
        let postProcessingSettings = TroubleshootingPostProcessingSettings(
            adjustmentEnabled: true,
            adjustmentSlope: 1.125,
            adjustmentIntercept: -4.5,
            adjustmentEmphasis: .normal,
            smoothingEnabled: true,
            smoothingAlgorithm: .kalman,
            smoothingPeriodMinutes: 30,
            smoothingStrength: 2,
            fiveMinuteReadings: .enabled,
            applyRange: .hoursAgo(3)
        )
        let entries: [TroubleshootingLogEntry] = [
            .standard(.configuration(.modeChanged(isMaster: false)), timestamp: referenceDate),
            .standard(.configuration(.followerSourceChanged(.libreLinkUp)), timestamp: referenceDate),
            .standard(.configuration(.cgmSourceChanged(.dexcomG7)), timestamp: referenceDate),
            .standard(.configuration(.cgmSourceDisconnected), timestamp: referenceDate),
            .standard(.configuration(.keepAliveChanged(.continuous)), timestamp: referenceDate),
            .standard(.configuration(.dexcomConnectionModeChanged(.coexistence)), timestamp: referenceDate),
            .standard(.configuration(.dexcomBluetoothChannelChanged(.receiverOrPump)), timestamp: referenceDate),
            .standard(.configuration(.dexcomBluetoothChannelChanged(.anubisExperimental)), timestamp: referenceDate),
            .standard(.configuration(.therapySourceChanged(.careLink)), timestamp: referenceDate),
            .standard(.configuration(.liveActivityChanged(.large)), timestamp: referenceDate),
            .standard(.configuration(.aidFollowerChanged(.openAPS)), timestamp: referenceDate),
            .standard(.configuration(.patientAliasChanged(isSet: true)), timestamp: referenceDate),
            .standard(.configuration(.credentialChanged(source: .careLink, field: .username, isSet: true)), timestamp: referenceDate),
            .standard(.configuration(.credentialChanged(source: .careLink, field: .password, isSet: false)), timestamp: referenceDate),
            .standard(.configuration(.followerVersionChanged(source: .libreLinkUp, previousVersion: "4.16.0", newVersion: "4.17.0")), timestamp: referenceDate),
            .standard(.configuration(.followerVersionChanged(source: .careLink, previousVersion: "3.6.0", newVersion: "3.8.0")), timestamp: referenceDate),
            .standard(.configuration(.postProcessingSettings(postProcessingSettings)), timestamp: referenceDate),
            .standard(.heartbeatReceived, timestamp: referenceDate)
        ]
        let report = makeReport(entries: entries)
        let messages = entries.map(report.message(for:))

        XCTAssertEqual(messages, [
            "App mode changed to Follower.",
            "Data source changed to LibreLinkUp.",
            "CGM source changed to Dexcom G7.",
            "The configured CGM was disconnected.",
            "Background keep-alive changed to Continuous.",
            "Dexcom connection mode changed to Co-existence.",
            "Dexcom Bluetooth channel changed to Slot 1: Receiver or Pump.",
            "Dexcom Bluetooth channel changed to Slot 3: Anubis Extra.",
            "Pump & Treatments source changed to CareLink.",
            "Live Activity changed to Large.",
            "AID follower type changed to Trio/iAPS/AAPS.",
            "Patient alias was changed.",
            "CareLink username was changed.",
            "CareLink password was removed.",
            "LibreLinkUp versions changed by user from 4.16.0 to 4.17.0.",
            "CareLink versions changed by user from 3.6.0 to 3.8.0.",
            "Post-processing settings: BG adjustment scale 1.12, offset -4.5, emphasis Normal; smoothing Kalman, strength 2, 30-minute period; 5-minute readings enabled. Applied from 3 hours ago.",
            "Heartbeat received."
        ])

        let encoded = try entries.map { try JSONEncoder.troubleshooting.encode($0) }
        let privateValues = ["patient@example.com", "secret-password", "A Patient Name"]
        for data in encoded {
            let json = String(decoding: data, as: UTF8.self)
            for value in privateValues { XCTAssertFalse(json.contains(value)) }
        }
    }

    func testSmoothingApplyReportsCompletePostProcessingStateWithoutInferringAdjustmentAction() {
        let settings = TroubleshootingPostProcessingSettings(
            adjustmentEnabled: false,
            adjustmentSlope: nil,
            adjustmentIntercept: nil,
            adjustmentEmphasis: .normal,
            smoothingEnabled: true,
            smoothingAlgorithm: .loess,
            smoothingPeriodMinutes: 30,
            smoothingStrength: 2,
            fiveMinuteReadings: .notApplicable,
            applyRange: .now
        )
        let entry = TroubleshootingLogEntry.standard(
            .configuration(.postProcessingSettings(settings)),
            timestamp: referenceDate
        )
        let message = makeReport(entries: [entry]).message(for: entry)

        XCTAssertEqual(
            message,
            "Post-processing settings: BG adjustment none; smoothing LOESS, strength 2, 30-minute period; 5-minute readings n/a. Applied from now."
        )
        XCTAssertFalse(message.contains("was disabled"))
    }

    func testSensorQualityMetricsAreRetainedAtMostOncePerHour() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let firstTime = referenceDate.addingTimeInterval(-2 * 60 * 60)
        let suppressedTime = firstTime.addingTimeInterval(30 * 60)
        let nextHourlyTime = firstTime.addingTimeInterval(60 * 60)

        for timestamp in [firstTime, suppressedTime, nextHourlyTime] {
            fixture.store.record(.standard(
                .sensorNoise(shortTermMgDl: 2.25, longTermMgDl: 3.5, status: .low),
                timestamp: timestamp
            ))
            fixture.store.record(.standard(
                .transmitterReadSuccess(percent: 98, missedReadings: 2, expectedReadings: 100, windowHours: 24),
                timestamp: timestamp
            ))
        }

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.filter {
            if case .sensorNoise = $0.kind { return true }
            return false
        }.count, 2)
        XCTAssertEqual(entries.filter {
            if case .transmitterReadSuccess = $0.kind { return true }
            return false
        }.count, 2)

        let report = makeReport(entries: entries)
        let noiseEntry = try XCTUnwrap(entries.first { if case .sensorNoise = $0.kind { return true }; return false })
        let readSuccessEntry = try XCTUnwrap(entries.first { if case .transmitterReadSuccess = $0.kind { return true }; return false })
        XCTAssertEqual(
            report.message(for: noiseEntry),
            "Sensor noise: 30-minute 2.25 mg/dL, 4-hour 3.5 mg/dL (status: Low)."
        )
        XCTAssertEqual(
            report.message(for: readSuccessEntry),
            "Transmitter read success: 98% over 24 hours (2 of 100 readings missed)."
        )
    }

    func testSensorNoiseAlertsAreNotSuppressedByHourlyMetricFiltering() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }

        fixture.store.record(.standard(
            .sensorNoise(shortTermMgDl: 8, longTermMgDl: 12, status: .veryHigh),
            timestamp: referenceDate
        ))
        fixture.store.record(.standard(
            .sensorHealthAlert(.persistentNoise),
            timestamp: referenceDate.addingTimeInterval(1)
        ))
        fixture.store.record(.standard(
            .sensorNoise(shortTermMgDl: 9, longTermMgDl: 13, status: .veryHigh),
            timestamp: referenceDate.addingTimeInterval(2)
        ))
        fixture.store.record(.standard(
            .sensorHealthAlert(.possibleFlatline),
            timestamp: referenceDate.addingTimeInterval(3)
        ))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.count, 3, "Only the repeated hourly metric should be suppressed")

        let report = makeReport(entries: entries)
        XCTAssertEqual(entries.map(report.message(for:)), [
            "Possible sensor flatline alert was triggered.",
            "Persistent sensor noise alert was triggered.",
            "Sensor noise: 30-minute 8 mg/dL, 4-hour 12 mg/dL (status: Very high)."
        ])
    }

    func testTransmitterSensorHealthConditionsUseControlledMessagesEvenWhenAlarmIsDisabled() {
        let sensorHealthAlerts: [TroubleshootingSensorHealthAlert] = [
            .dexcomExcessNoise,
            .dexcomTemporarySensorIssue,
            .dexcomQuestionMarks,
            .dexcomSensorFailure,
            .dexcomTransmitterFailure,
            .libreSensorFailure,
            .dexcomTransmitterBatteryFailure
        ]
        let entries = sensorHealthAlerts.enumerated().map { index, alert in
            TroubleshootingLogEntry.standard(
                .sensorHealthAlert(alert),
                timestamp: referenceDate.addingTimeInterval(TimeInterval(index))
            )
        } + [
            .standard(.alert(
                kindRawValue: AlertKind.sensorTransmitterFailure.rawValue,
                activity: .disabled
            ), timestamp: referenceDate.addingTimeInterval(10))
        ]
        let report = makeReport(entries: entries)

        XCTAssertEqual(entries.map(report.message(for:)), [
            "Dexcom reported excessive sensor noise.",
            "Dexcom reported a temporary sensor issue.",
            "Dexcom reported a sensor question-mark state.",
            "Dexcom reported a sensor failure.",
            "Dexcom reported a transmitter failure.",
            "Libre reported a sensor failure.",
            "Dexcom reported a transmitter battery failure.",
            "Sensor/Transmitter Failure alert condition was met, but the alert is disabled."
        ])
    }

    func testDataManagementMessagesContainOnlyOperationAndAggregateCount() throws {
        let entries: [TroubleshootingLogEntry] = [
            .standard(.dataManagement(.automaticCleanupChanged(enabled: true)), timestamp: referenceDate),
            .standard(.dataManagement(.retentionChanged(days: 90)), timestamp: referenceDate),
            .standard(.dataManagement(.deletionCompleted(itemCount: 42)), timestamp: referenceDate),
            .standard(.dataManagement(.cleanupCompleted(itemCount: 7)), timestamp: referenceDate),
            .standard(.dataManagement(.backupCreated), timestamp: referenceDate),
            .standard(.dataManagement(.backupRestored), timestamp: referenceDate),
            .standard(.dataManagement(.operationFailed), timestamp: referenceDate)
        ]
        let report = makeReport(entries: entries)

        XCTAssertEqual(entries.map(report.message(for:)), [
            "Automatic data cleanup was enabled.",
            "Data retention changed to 90 days.",
            "Data deletion completed: 42 records removed.",
            "Automatic data cleanup completed: 7 records removed.",
            "A data backup was created.",
            "A data backup was restored.",
            "A data management operation failed."
        ])

        // Data-management traces never accept file names, backup passwords or import endpoints.
        // This assertion protects that boundary if the typed payload is expanded in the future.
        let encoded = try entries.map { try JSONEncoder.troubleshooting.encode($0) }
        for data in encoded {
            let json = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(json.contains("private-backup.xdripbackup"))
            XCTAssertFalse(json.contains("secret-password"))
            XCTAssertFalse(json.contains("https://example.com"))
        }
    }

    func testCalibrationActivityReportsTheSubmittedReadinessConditions() {
        let readiness = TroubleshootingCalibrationReadiness(
            calibrationValue: .bad,
            stableTrend: .good,
            sensorNoise: .caution,
            overall: .bad
        )
        let entry = TroubleshootingLogEntry.standard(
            .calibrationAccepted(mgDl: 55, readiness: readiness),
            timestamp: referenceDate
        )

        XCTAssertEqual(
            makeReport(entries: [entry]).message(for: entry),
            "Calibration accepted: 55 mg/dL. Guidance was red " +
                "(calibration value red, trend green, sensor noise orange)."
        )
    }

    func testLegacyCalibrationActivityDecodesWithoutReadiness() throws {
        let data = Data(#"{"calibrationAccepted":{"mgDl":100}}"#.utf8)

        let kind = try JSONDecoder().decode(TroubleshootingLogKind.self, from: data)

        XCTAssertEqual(kind, .calibrationAccepted(mgDl: 100, readiness: nil))
    }

    func testTransmitterCalibrationTransitionsRemainTypedAndReadable() throws {
        let entries: [TroubleshootingLogEntry] = [
            .standard(.transmitterCalibration(.processing), timestamp: referenceDate),
            .standard(.transmitterCalibration(.completedHigh), timestamp: referenceDate),
            .standard(.transmitterCalibration(.completedLow), timestamp: referenceDate),
            .standard(.transmitterCalibration(.rejected(.outsideRange)), timestamp: referenceDate),
            .standard(.transmitterCalibration(.notPermitted), timestamp: referenceDate)
        ]
        let report = makeReport(entries: entries)

        XCTAssertEqual(entries.map(report.message(for:)), [
            "The transmitter is processing the calibration.",
            "The transmitter completed the calibration with high confidence.",
            "The transmitter completed the calibration with low confidence.",
            "The transmitter rejected the calibration: value outside the permitted range.",
            "The transmitter reported that calibration is not permitted."
        ])

        for entry in entries {
            XCTAssertEqual(
                try JSONDecoder.troubleshooting.decode(
                    TroubleshootingLogEntry.self,
                    from: JSONEncoder.troubleshooting.encode(entry)
                ),
                entry
            )
        }
    }

    func testEmptyReportExplainsThatNoHistoryExists() {
        XCTAssertTrue(makeReport(entries: []).reportText.contains(
            "No troubleshooting information was recorded during this period."
        ))
    }

    func testActivityLogFilterMatchesRenderedMessagesAndRestoresFullListForBlankText() {
        let entries: [TroubleshootingLogEntry] = [
            .standard(.heartbeatReceived, timestamp: referenceDate),
            .standard(.app(.started), timestamp: referenceDate.addingTimeInterval(-1)),
            .standard(.glucoseAccepted(
                mgDl: 123,
                source: .careLink,
                measuredAt: referenceDate.addingTimeInterval(-2)
            ), timestamp: referenceDate.addingTimeInterval(-2))
        ]
        let report = makeReport(entries: entries)

        XCTAssertEqual(report.entries(matching: "HEARTbeat").map(\.kind), [
            .heartbeatReceived
        ])
        XCTAssertEqual(report.entries(matching: "New reading: 123").map(\.kind), [
            entries[2].kind
        ])
        XCTAssertEqual(report.entries(matching: "no match"), [])
        XCTAssertEqual(report.entries(matching: "  \n "), entries)
    }

    func testDexcomBatteryActivityKeepsFirstResultThenUsesTwelveHourCadence() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let source = TroubleshootingLogSource.dexcomG7

        fixture.store.record(.detailed(.dexcomBattery(
            source: source,
            status: .green,
            voltageBMillivolts: 2_900,
            isFirstReading: true
        ), timestamp: referenceDate.addingTimeInterval(-13 * 60 * 60)))
        fixture.store.record(.detailed(.dexcomBattery(
            source: source,
            status: .green,
            voltageBMillivolts: 2_890,
            isFirstReading: false
        ), timestamp: referenceDate.addingTimeInterval(-12 * 60 * 60)))
        fixture.store.record(.detailed(.dexcomBattery(
            source: source,
            status: .green,
            voltageBMillivolts: 2_880,
            isFirstReading: false
        ), timestamp: referenceDate.addingTimeInterval(-60 * 60)))

        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(
            makeReport(entries: entries).message(for: try XCTUnwrap(entries.first)),
            "Dexcom G7 battery status is green. Voltage B is 2880 mV."
        )
    }

    func testDexcomBatteryActivityKeepsTransitionsRecoveryAndEveryRedResult() {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let source = TroubleshootingLogSource.dexcomG7
        let states: [(DexcomBatteryStatus, Int, TimeInterval)] = [
            (.green, 2_900, -5 * 60 * 60),
            (.yellow, 2_750, -4 * 60 * 60),
            (.green, 2_820, -3 * 60 * 60),
            (.red, 2_690, -2 * 60 * 60),
            (.red, 2_680, -60 * 60)
        ]

        for (index, state) in states.enumerated() {
            fixture.store.record(.detailed(.dexcomBattery(
                source: source,
                status: state.0,
                voltageBMillivolts: state.1,
                isFirstReading: index == 0
            ), timestamp: referenceDate.addingTimeInterval(state.2)))
        }

        XCTAssertEqual(fixture.store.snapshot().count, states.count)
    }

    func testDexcomBatteryCadenceIsReplayedAcrossRestart() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        let entries = [0, 1, 13].map { hour -> TroubleshootingLogEntry in
            .detailed(.dexcomBattery(
                source: .dexcomG7,
                status: .yellow,
                voltageBMillivolts: 2_750,
                isFirstReading: hour == 0
            ), timestamp: referenceDate.addingTimeInterval(TimeInterval(hour - 14) * 60 * 60))
        }
        let oldFile = try entries.reduce(into: Data()) { data, entry in
            data.append(try JSONEncoder.troubleshooting.encode(entry))
            data.append(UInt8(0x0A))
        }
        try oldFile.write(to: fixture.fileURL)

        let reloadedStore = TroubleshootingLogStore(fileURL: fixture.fileURL, now: { self.referenceDate })
        XCTAssertEqual(reloadedStore.snapshot().count, 2)
    }

    private var appInfo: TroubleshootingLogAppInfo {
        makeAppInfo()
    }

    private func makeAppInfo() -> TroubleshootingLogAppInfo {
        TroubleshootingLogAppInfo(
            projectName: "xdripswift",
            appName: "xDrip4iOS",
            version: "7.2.1",
            deviceClass: "iPhone",
            systemVersion: "19.0",
            modeDescription: "Follower",
            dataSourceDescription: "Nightscout",
            dexcomConnectionModeDescription: "Co-existence",
            dexcomBluetoothChannelDescription: "Mobile App",
            dexcomSensorCode: "1234",
            dexcomBatteryDescription: "Yellow, Voltage A 2880 mV, Voltage B 2750 mV",
            unitDescription: "mg/dL",
            keepAliveDescription: "Normal",
            processingLines: ["BG adjustment: None", "Smoothing: None", "5-minute readings: Disabled"],
            integrationLines: ["Apple Health: Enabled"]
        )
    }

    private func makeReport(
        entries: [TroubleshootingLogEntry],
        usesMgDl: Bool = true,
        timeZone: TimeZone = .gmt
    ) -> TroubleshootingLogReportBuilder {
        TroubleshootingLogReportBuilder(
            entries: entries,
            usesMgDl: usesMgDl,
            appInfo: appInfo,
            generatedAt: referenceDate,
            timeZone: timeZone
        )
    }

    private func makeStore(
        maximumEntryCount: Int = 5_000,
        maximumFileSize: Int = 1_024 * 1_024
    ) -> (store: TroubleshootingLogStore, directory: URL, fileURL: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TroubleshootingLogTests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("log.jsonl")
        let store = TroubleshootingLogStore(
            fileURL: fileURL,
            maximumEntryCount: maximumEntryCount,
            maximumFileSize: maximumFileSize,
            now: { self.referenceDate }
        )
        return (store, directory, fileURL)
    }

    private func removeFixture(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }
}

private extension JSONEncoder {
    static var troubleshooting: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var troubleshooting: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension Data.SubSequence {
    var data: Data { Data(self) }
}

extension TroubleshootingLogTests {
    func testLibre3AuthenticationKeepsFailureAndOneRecoveryAcrossReplay() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let activities: [TroubleshootingCGMActivity] = [
            .authenticationSucceeded, .authenticationStarted, .authenticationFailed,
            .authenticationStarted, .authenticationFailed, .authenticationSucceeded, .authenticationSucceeded
        ]
        for (index, activity) in activities.enumerated() {
            fixture.store.record(.standard(.cgm(source: .libre3, activity: activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
        }
        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.map(\.kind), [
            .cgm(source: .libre3, activity: .authenticationRecovered),
            .cgm(source: .libre3, activity: .authenticationFailed),
            // The first pairing start is useful context. Subsequent retries are omitted.
            .cgm(source: .libre3, activity: .authenticationStarted)
        ])
        XCTAssertEqual(TroubleshootingLogStore(fileURL: fixture.fileURL).snapshot().map(\.kind), entries.map(\.kind))
    }

    func testLibreProvisioningKeepsOnlyProblemAndRecovery() throws {
        for source in [TroubleshootingLogSource.libre3, .libre2Gen2] {
            let fixture = makeStore()
            defer { removeFixture(fixture.directory) }
            for (index, activity) in [TroubleshootingCGMActivity.credentialsReady, .credentialsUnavailable, .credentialsUnavailable, .credentialsReady, .credentialsReady].enumerated() {
                fixture.store.record(.standard(.cgm(source: source, activity: activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
            }
            XCTAssertEqual(fixture.store.snapshot().map(\.kind), [
                .cgm(source: source, activity: .credentialsReady),
                .cgm(source: source, activity: .credentialsUnavailable)
            ])
        }
    }

    func testLibre3NFCNextAttemptKeepsItsOwnConnectionOutcome() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let activities: [TroubleshootingCGMActivity] = [.nfcScanStarted, .nfcScanCancelled, .nfcScanStarted, .nfcScanSucceeded, .connected, .connected]
        for (index, activity) in activities.enumerated() {
            fixture.store.record(.standard(.cgm(source: .libre3, activity: activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
        }
        XCTAssertEqual(fixture.store.snapshot().count, 5)
        XCTAssertEqual(fixture.store.snapshot().first?.kind, .cgm(source: .libre3, activity: .connected))
    }

    func testLibre3SensorExpiryIsNotReportedAsSensorFailure() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        for (index, activity) in [TroubleshootingCGMActivity.sensorOkay, .sensorCheckRequired, .sensorCheckRequired, .sensorOkay, .sensorOkay, .sensorExpired, .sensorExpired].enumerated() {
            fixture.store.record(.standard(.cgm(source: .libre3, activity: activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
        }
        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.count, 3)
        let text = makeReport(entries: entries).reportText
        XCTAssertTrue(text.contains("sensor session ended"))
        XCTAssertFalse(text.contains("sensor failure"))
    }

    func testLibre3LookupEventsContainNoAccountDetails() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        for (index, activity) in [TroubleshootingCGMActivity.accountLookupStarted, .accountLookupFailed, .accountLookupStarted, .accountLookupSucceeded].enumerated() {
            fixture.store.record(.standard(.cgm(source: .libre3, activity: activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
        }
        let entries = fixture.store.snapshot()
        XCTAssertEqual(entries.count, 4)
        let text = makeReport(entries: entries).reportText
        XCTAssertTrue(text.contains("Account ID lookup succeeded"))
        XCTAssertFalse(text.contains("password"))
    }
}

extension TroubleshootingLogTests {
    func testLibre3ManualReconnectDoesNotLoseAuthenticationRecovery() throws {
        let fixture = makeStore()
        defer { removeFixture(fixture.directory) }
        let activities: [TroubleshootingCGMActivity] = [.authenticationFailed, .disconnected, .connectionRequested, .connected, .authenticationSucceeded]
        for (index, activity) in activities.enumerated() {
            fixture.store.record(.standard(.cgm(source: .libre3, activity: activity), timestamp: referenceDate.addingTimeInterval(Double(index))))
        }
        XCTAssertEqual(fixture.store.snapshot().first?.kind, .cgm(source: .libre3, activity: .authenticationRecovered))
    }
}


extension TroubleshootingLogTests {
    func testActivityLogSharesNamedUTF8TextFile() throws {
        let text = "NovoPen Echo Plus (bolus): NFC scan successful\n2 boluses imported\n1 purge shot ignored"
        let attachment = SettingsReportAttachment(name: ConstantsTrace.activityLogFileName, data: Data(text.utf8))
        let share = try SettingsIssueReportFiles.createShare([attachment])
        defer { try? FileManager.default.removeItem(at: share.directory) }

        let file = try XCTUnwrap(share.files.first)
        XCTAssertEqual(file.lastPathComponent, "xdripactivitylog.txt")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
    }

    @MainActor func testIssueReportShareWorksWithoutMailAndCleansUpAfterDismissal() async throws {
        let report = TraceReportFixture()
        report.mailConfigured = false
        await report.presenter.requestTraceShare()?.value
        let share = try XCTUnwrap(report.presenter.traceShare)
        XCTAssertEqual(share.files.map(\.lastPathComponent), ["phone.log", "appinfo.txt"])
        XCTAssertEqual(try Data(contentsOf: share.files[0]), Data("Phone logs".utf8))
        XCTAssertFalse(report.router.showsTraceEmail)
        XCTAssertNil(report.presenter.alert)
        report.presenter.requestTraceShare()
        report.presenter.requestTraceEmail()
        XCTAssertEqual(report.presenter.traceShare?.id, share.id)
        XCTAssertFalse(report.router.showsTraceEmail)
        report.presenter.cancelTraceEmailPreparation()
        XCTAssertTrue(FileManager.default.fileExists(atPath: share.directory.path))
        report.presenter.clearTraceShare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: share.directory.path))
        XCTAssertNil(report.presenter.traceShare)
    }

    @MainActor func testIssueReportShareWaitsForWatchSnapshot() async throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        XCTAssertNil(report.presenter.requestTraceShare())
        report.presenter.requestTraceEmail()
        XCTAssertNil(report.presenter.traceShare)
        XCTAssertFalse(report.router.showsTraceEmail)
        let logs = Data("Requested Watch logs".utf8)
        report.presenter.receiveTraceWatchLog(requestID: try XCTUnwrap(report.requestID), data: logs, failed: false)
        XCTAssertNil(report.presenter.traceShare)
        await report.presenter.requestTraceShare()?.value
        let share = try XCTUnwrap(report.presenter.traceShare)
        XCTAssertEqual(share.files.count, 3)
        XCTAssertEqual(share.files.last?.lastPathComponent, SettingsActionPresenter.traceWatchLogFilename)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(share.files.last)), logs)
        report.presenter.clearTraceShare()
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertNil(report.presenter.traceWatchLogData)
    }

    @MainActor func testIssueReportEmptyShareShowsPreparationError() async {
        let report = TraceReportFixture()
        report.attachments = []
        await report.presenter.requestTraceShare()?.value
        XCTAssertNil(report.presenter.traceShare)
        XCTAssertNotNil(report.presenter.alert)
        XCTAssertFalse(report.router.showsTraceEmail)
    }

    @MainActor func testIssueReportSharesTheSameCrashAndWatchAttachmentsAsMail() async throws {
        let report = TraceReportFixture()
        let crashLog = Data("{\"crashes\":[]}".utf8)
        let crashLogName = "xdripcrashlog.json"
        let attachmentsWithoutCrash = SettingsIssueReportFiles.attachments(watchLogData: nil, crashData: nil)
        XCTAssertFalse(attachmentsWithoutCrash.contains { $0.name == crashLogName })
        report.crashData = crashLog
        let watch = Data("Requested Watch logs".utf8)
        report.presenter.setIncludeTraceWatchLogs(true)
        report.presenter.receiveTraceWatchLog(requestID: try XCTUnwrap(report.requestID), data: watch, failed: false)
        report.presenter.requestTraceEmail()
        let mail = report.presenter.traceEmailAttachments
        XCTAssertEqual(mail.first { $0.name == crashLogName }?.mimeType, "application/json")
        XCTAssertEqual(mail.first { $0.name == crashLogName }?.data, crashLog)
        XCTAssertEqual(mail.first { $0.name == SettingsActionPresenter.traceWatchLogFilename }?.data, watch)
        report.router.showsTraceEmail = false
        await report.presenter.requestTraceShare()?.value
        let share = try XCTUnwrap(report.presenter.traceShare)
        defer { report.presenter.clearTraceShare() }
        for name in [crashLogName, SettingsActionPresenter.traceWatchLogFilename] {
            let file = try XCTUnwrap(share.files.first { $0.lastPathComponent == name })
            XCTAssertEqual(try Data(contentsOf: file), mail.first { $0.name == name }?.data)
        }
    }

    @MainActor func testIssueReportCancelsShareWhenLeavingTheReport() async throws {
        let report = TraceReportFixture()
        report.router.show(.troubleshootingLog)
        let staging = try XCTUnwrap(report.presenter.requestTraceShare())
        XCTAssertNil(report.presenter.requestTraceShare())
        report.presenter.requestTraceEmail()
        XCTAssertFalse(report.router.showsTraceEmail)
        report.router.closeCurrentView()
        report.presenter.traceReportNavigationChanged()
        await staging.value
        XCTAssertNil(report.presenter.traceShare)
        XCTAssertNil(report.presenter.alert)
        await report.presenter.requestTraceShare()?.value
        XCTAssertNotNil(report.presenter.traceShare)
        report.presenter.clearTraceShare()
    }

    @MainActor func testIssueReportEmailOpensWithoutGuidanceConfirmation() {
        let report = TraceReportFixture()
        report.presenter.requestTraceEmail()
        XCTAssertTrue(report.router.showsTraceEmail)
        XCTAssertNil(report.presenter.confirmation)
        XCTAssertNil(report.presenter.alert)
    }

    @MainActor func testIssueReportEmailStillRequiresConfiguredMail() {
        let report = TraceReportFixture()
        report.mailConfigured = false
        report.presenter.requestTraceEmail()
        XCTAssertFalse(report.router.showsTraceEmail)
        XCTAssertNil(report.presenter.confirmation)
        XCTAssertNotNil(report.presenter.alert)
    }

    @MainActor func testIssueReportEmailWaitsForRequestedWatchLogs() throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        report.presenter.requestTraceEmail()
        XCTAssertFalse(report.router.showsTraceEmail)
        XCTAssertNil(report.presenter.confirmation)
        report.presenter.receiveTraceWatchLog(requestID: try XCTUnwrap(report.requestID), data: Data("Watch logs".utf8), failed: false)
        report.presenter.requestTraceEmail()
        XCTAssertTrue(report.router.showsTraceEmail)
        XCTAssertNil(report.presenter.confirmation)
        XCTAssertNil(report.presenter.alert)
    }

    @MainActor func testIssueReportWithoutWatchSelectionOpensImmediately() {
        let report = TraceReportFixture()
        report.presenter.requestTraceEmail()
        XCTAssertTrue(report.router.showsTraceEmail)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertNil(report.requestID)
    }

    @MainActor func testIssueReportWatchConfirmationStartsOnlyAfterYes() throws {
        let report = TraceReportFixture()
        report.presenter.confirmTraceWatchLogs(true)
        let confirmation = try XCTUnwrap(report.presenter.confirmation)
        XCTAssertEqual(confirmation.actionTitle, Texts_Common.yes)
        XCTAssertEqual(confirmation.cancelTitle, Texts_Common.Cancel)
        let message = try XCTUnwrap(confirmation.message)
        XCTAssertTrue(message.contains(ConstantsHomeView.applicationName))
        XCTAssertEqual(message.components(separatedBy: "\n\n").count, 2)
        XCTAssertNil(report.requestID)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        report.now += 20
        confirmation.action()
        XCTAssertNotNil(report.requestID)
        XCTAssertTrue(report.presenter.preparingTraceEmail)
        report.now += 7
        report.presenter.receiveTraceWatchLog(requestID: report.requestID, data: Data("fresh".utf8), failed: false)
        XCTAssertNotNil(report.presenter.traceWatchLogData)
    }

    @MainActor func testIssueReportWatchConfirmationCancelDoesNotRequestLogs() throws {
        let report = TraceReportFixture()
        report.presenter.confirmTraceWatchLogs(true)
        let confirmation = try XCTUnwrap(report.presenter.confirmation)
        confirmation.cancel?()
        XCTAssertNil(report.presenter.confirmation)
        XCTAssertNil(report.requestID)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertFalse(report.presenter.preparingTraceEmail)
    }

    @MainActor func testIssueReportWatchConfirmationRechecksConnection() throws {
        let report = TraceReportFixture()
        report.presenter.confirmTraceWatchLogs(true)
        let confirmation = try XCTUnwrap(report.presenter.confirmation)
        report.connectionAvailable = false
        confirmation.action()
        XCTAssertNil(report.requestID)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
    }

    @MainActor func testIssueReportWatchLogsRemainAvailableWhileCollectionIsPaused() throws {
        let defaults = UserDefaults.standard
        let keys = [DirectWatchSettings.configurationKey, DirectWatchSettings.collectionControlKey,
                    DirectWatchSettings.unavailableReasonKey]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
        }
        let report = TraceReportFixture()
        let configuration = try XCTUnwrap(report.configuration)
        defaults.set(try JSONEncoder().encode(configuration), forKey: DirectWatchSettings.configurationKey)
        defaults.removeObject(forKey: DirectWatchSettings.collectionControlKey)
        defaults.removeObject(forKey: DirectWatchSettings.unavailableReasonKey)
        let presenter = SettingsActionPresenter(router: report.router, traceNotifications: report.notifications,
                                               traceUptime: { report.now })
        XCTAssertTrue(presenter.traceWatchLogsAvailable)
        presenter.setIncludeTraceWatchLogs(true)
        let requestID = try XCTUnwrap(report.requestID)

        let pause = DirectWatchCollectionControl(connection: configuration.connectionIdentity, isPaused: true)
        defaults.set(try JSONEncoder().encode(pause), forKey: DirectWatchSettings.collectionControlKey)
        XCTAssertTrue(DirectWatchSettings.watchIsPaused)
        presenter.traceReportConfigurationChanged()
        XCTAssertTrue(presenter.traceWatchLogsAvailable)
        XCTAssertTrue(presenter.includeTraceWatchLogs)
        XCTAssertTrue(presenter.preparingTraceEmail)
        let data = Data("Paused Watch logs".utf8)
        presenter.receiveTraceWatchLog(requestID: requestID, data: data, failed: false)
        XCTAssertEqual(presenter.traceWatchLogData, data)
        XCTAssertFalse(presenter.preparingTraceEmail)

        presenter.setIncludeTraceWatchLogs(false)
        presenter.setIncludeTraceWatchLogs(true)
        XCTAssertEqual(report.requestCount, 2)
        XCTAssertTrue(presenter.preparingTraceEmail)
        presenter.cancelTraceEmailPreparation()
    }

    @MainActor func testIssueReportIncludesLogsForPreparedLibreAndRejectsRemovedOrWrongWatch() throws {
        let report = TraceReportFixture()
        report.configuration = nil
        let standbyID = DirectWatchPolicyControls.Standby.ID(
            binding: .init(watchID: try XCTUnwrap(report.selectedWatchID), deviceID: "libre", sensorSessionID: "sensor"),
            generation: UUID(), revision: 1
        )
        report.standby = .init(id: standbyID, state: .pending)
        XCTAssertFalse(report.presenter.traceWatchLogsAvailable)

        report.standby = .init(id: standbyID, state: .ready)
        XCTAssertTrue(report.presenter.traceWatchLogsAvailable)
        report.presenter.setIncludeTraceWatchLogs(true)
        let requestID = try XCTUnwrap(report.requestID)
        let data = Data("Libre Watch log".utf8)
        report.presenter.receiveTraceWatchLog(requestID: requestID, data: data, failed: false)
        XCTAssertEqual(report.presenter.traceWatchLogData, data)

        report.selectedWatchID = "another-watch"
        report.presenter.traceReportConfigurationChanged()
        XCTAssertFalse(report.presenter.traceWatchLogsAvailable)
        XCTAssertNil(report.presenter.traceWatchLogData)

        report.selectedWatchID = standbyID.binding.watchID
        report.standby = .init(id: standbyID, state: .removed)
        XCTAssertFalse(report.presenter.traceWatchLogsAvailable)
    }

    @MainActor func testIssueReportWatchSelectionRequiresAvailableConnection() {
        let report = TraceReportFixture()
        report.connectionAvailable = false
        XCTAssertFalse(report.presenter.traceWatchLogsAvailable)
        report.presenter.setIncludeTraceWatchLogs(true)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertNil(report.requestID)
        report.connectionAvailable = true
        report.configuration = nil
        report.presenter.setIncludeTraceWatchLogs(true)
        XCTAssertFalse(report.presenter.traceWatchLogsAvailable)
        XCTAssertNil(report.requestID)
    }

    @MainActor func testIssueReportWaitsForMatchingLogsAndAnExplicitSend() throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        let id = try XCTUnwrap(report.requestID)
        XCTAssertTrue(report.presenter.preparingTraceEmail)
        report.presenter.requestTraceEmail()
        XCTAssertFalse(report.router.showsTraceEmail)
        let data = Data("fresh Watch log".utf8)
        report.presenter.receiveTraceWatchLog(requestID: nil, data: data, failed: false)
        report.presenter.receiveTraceWatchLog(requestID: "old", data: data, failed: false)
        report.presenter.receiveTraceWatchLog(requestID: id, data: nil, failed: false)
        XCTAssertTrue(report.presenter.preparingTraceEmail)
        report.now += 7
        report.presenter.receiveTraceWatchLog(requestID: id, data: data, failed: false)
        XCTAssertEqual(report.presenter.traceWatchLogData, data)
        XCTAssertFalse(report.presenter.preparingTraceEmail)
        XCTAssertTrue(report.presenter.includeTraceWatchLogs)
        XCTAssertFalse(report.router.showsTraceEmail)
        report.presenter.traceReportDeadlineReached(requestID: id)
        XCTAssertNil(report.presenter.alert)
        report.presenter.requestTraceEmail()
        XCTAssertTrue(report.router.showsTraceEmail)
        report.presenter.cancelTraceEmailPreparation()
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertNil(report.presenter.traceWatchLogData)
    }

    @MainActor func testIssueReportTimeoutAndFailureResetSelectionWithoutOpeningMail() throws {
        for failure in [false, true] {
            let report = TraceReportFixture()
            report.presenter.setIncludeTraceWatchLogs(true)
            let id = try XCTUnwrap(report.requestID)
            if failure {
                report.presenter.receiveTraceWatchLog(requestID: id, data: nil, failed: true)
            } else {
                report.now += 8
                report.presenter.traceReportDeadlineReached(requestID: id)
            }
            XCTAssertFalse(report.router.showsTraceEmail)
            XCTAssertFalse(report.presenter.preparingTraceEmail)
            XCTAssertFalse(report.presenter.includeTraceWatchLogs)
            XCTAssertNil(report.presenter.traceWatchLogData)
            XCTAssertNotNil(report.presenter.alert)
            report.presenter.receiveTraceWatchLog(requestID: id, data: Data("late".utf8), failed: false)
            XCTAssertNil(report.presenter.traceWatchLogData)
            report.presenter.requestTraceEmail()
            XCTAssertTrue(report.router.showsTraceEmail)
        }
    }

    @MainActor func testIssueReportRejectsReceiptAtEightSecondDeadline() throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        report.now += 8
        report.presenter.receiveTraceWatchLog(requestID: try XCTUnwrap(report.requestID), data: Data("late".utf8), failed: false)
        XCTAssertFalse(report.router.showsTraceEmail)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertNil(report.presenter.traceWatchLogData)
        XCTAssertNotNil(report.presenter.alert)
    }

    @MainActor func testIssueReportCancelledRequestCannotFinishNewRequest() throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        let oldID = try XCTUnwrap(report.requestID)
        report.presenter.setIncludeTraceWatchLogs(true)
        XCTAssertEqual(report.requestCount, 1)
        report.presenter.setIncludeTraceWatchLogs(false)
        XCTAssertFalse(report.presenter.preparingTraceEmail)
        report.presenter.setIncludeTraceWatchLogs(true)
        let newID = try XCTUnwrap(report.requestID)
        XCTAssertNotEqual(oldID, newID)
        report.presenter.traceReportDeadlineReached(requestID: oldID)
        report.presenter.receiveTraceWatchLog(requestID: oldID, data: Data("old".utf8), failed: false)
        XCTAssertTrue(report.presenter.preparingTraceEmail)
        report.presenter.receiveTraceWatchLog(requestID: newID, data: Data("new".utf8), failed: false)
        XCTAssertEqual(report.presenter.traceWatchLogData, Data("new".utf8))
        XCTAssertFalse(report.router.showsTraceEmail)
    }

    @MainActor func testIssueReportNavigationAndConnectionChangesCancelSelection() throws {
        let report = TraceReportFixture()
        report.router.path = [SettingsRoute(.troubleshootingLog)]
        report.presenter.setIncludeTraceWatchLogs(true)
        let id = try XCTUnwrap(report.requestID)
        report.router.path.removeAll()
        report.presenter.traceReportNavigationChanged()
        report.presenter.receiveTraceWatchLog(requestID: id, data: Data("late".utf8), failed: false)
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertFalse(report.router.showsTraceEmail)
        report.presenter.setIncludeTraceWatchLogs(true)
        report.configuration?.sensorStartDate += 300
        report.presenter.traceReportConfigurationChanged()
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertFalse(report.router.showsTraceEmail)
        report.presenter.setIncludeTraceWatchLogs(true)
        report.connectionAvailable = false
        report.presenter.traceReportConfigurationChanged()
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertFalse(report.presenter.traceWatchLogsAvailable)
    }

    @MainActor func testIssueReportReadyLogsAreInvalidatedWhenConnectionChanges() throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        report.presenter.receiveTraceWatchLog(requestID: try XCTUnwrap(report.requestID), data: Data("original".utf8), failed: false)
        report.configuration = DirectWatchConfiguration(
            transmitterID: "DX0112", slot: 2, isAnubis: false, sensorStartDate: Date(timeIntervalSince1970: 1_800_000_000),
            isMgDl: true, low: 70, high: 180, family: .g7, pairingCode: "1234")
        report.presenter.traceReportConfigurationChanged()
        XCTAssertFalse(report.presenter.includeTraceWatchLogs)
        XCTAssertNil(report.presenter.traceWatchLogData)
        XCTAssertFalse(report.router.showsTraceEmail)
    }

    @MainActor func testIssueReportUsesReceiptObserverWithoutOpeningMail() async throws {
        let report = TraceReportFixture()
        report.presenter.setIncludeTraceWatchLogs(true)
        let id = try XCTUnwrap(report.requestID)
        let received = expectation(description: "Matching Watch logs received")
        let observation = report.presenter.$preparingTraceEmail.filter { !$0 }.prefix(1).sink { _ in received.fulfill() }
        defer { observation.cancel() }
        report.notifications.post(name: DirectWatchSettings.logsChanged, object: nil,
                                  userInfo: [DirectWatchSettings.logRequestIDKey: id, DirectWatchSettings.logDataKey: Data("original".utf8)])
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(report.presenter.traceWatchLogData, Data("original".utf8))
        XCTAssertFalse(report.router.showsTraceEmail)
    }
}

@MainActor private final class TraceReportFixture {
    let router = SettingsRouter()
    let notifications = NotificationCenter()
    var now: TimeInterval = 100
    var connectionAvailable = true
    var mailConfigured = true
    var crashData: Data?
    var attachments = [SettingsReportAttachment(name: "phone.log", data: Data("Phone logs".utf8)),
                       SettingsReportAttachment(name: "appinfo.txt", data: Data("App info".utf8))]
    var configuration: DirectWatchConfiguration? = DirectWatchConfiguration(
        transmitterID: "DX0112", slot: 3, isAnubis: false, sensorStartDate: Date(timeIntervalSince1970: 1_800_000_000),
        isMgDl: true, low: 70, high: 180, family: .g7, pairingCode: "1234")
    var standby: DirectWatchPolicyControls.Standby?
    var selectedWatchID: String? = "paired-watch"
    var requestID: String?
    var requestCount = 0
    private var observer: NSObjectProtocol?
    lazy var presenter = SettingsActionPresenter(router: router, traceNotifications: notifications,
                                                 traceUptime: { [unowned self] in now },
                                                 traceWatchConnection: { [unowned self] in
                                                     guard connectionAvailable else { return nil }
                                                     return IssueReportWatchConnection(dexcom: configuration, standby: standby, selectedWatchID: selectedWatchID)
                                                 },
                                                 traceCanSendMail: { [unowned self] in mailConfigured },
                                                 traceAttachments: { [unowned self] watchLogs in
                                                     if let crashData {
                                                         return SettingsIssueReportFiles.attachments(watchLogData: watchLogs, crashData: crashData)
                                                     }
                                                     return attachments + (watchLogs.map { [SettingsReportAttachment(name: SettingsActionPresenter.traceWatchLogFilename, data: $0)] } ?? [])
                                                 })

    init() {
        observer = notifications.addObserver(forName: DirectWatchSettings.requestLogs, object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.requestID = notification.userInfo?[DirectWatchSettings.logRequestIDKey] as? String
                self?.requestCount += 1
            }
        }
    }

    deinit {
        if let observer { notifications.removeObserver(observer) }
    }
}
