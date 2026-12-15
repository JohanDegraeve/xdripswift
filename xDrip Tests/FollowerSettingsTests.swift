//
//  FollowerSettingsTests.swift
//  xdripTests
//
//  Created by Paul Plant on 8/8/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
@testable import xdrip

final class FollowerSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suiteName = "FollowerSettingsTests"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    // MARK: - Connection presentation

    func testNightscoutRequiresEnabledValidURL() {
        defaults.nightscoutEnabled = false
        defaults.nightscoutUrl = "https://example.com"
        XCTAssertEqual(status(.nightscout).state, .notConfigured)

        defaults.nightscoutEnabled = true
        defaults.nightscoutUrl = "not a URL"
        XCTAssertEqual(status(.nightscout).state, .notConfigured)

        defaults.nightscoutUrl = "https://example.com"
        XCTAssertEqual(status(.nightscout).state, .checking)
    }

    func testLibreTermsTakePrecedenceOverLoginFailure() {
        defaults.libreLinkUpEmail = "user@example.com"
        defaults.libreLinkUpPassword = "password"
        defaults.libreLinkUpPreventLogin = true
        defaults.libreLinkUpReAcceptNeeded = true
        XCTAssertEqual(status(.libreLinkUp).state, .acceptTerms)

        defaults.libreLinkUpReAcceptNeeded = false
        XCTAssertEqual(status(.libreLinkUp).state, .failed)
    }

    func testDexcomRegionAloneDoesNotMeanConnected() {
        defaults.dexcomShareAccountName = "account"
        defaults.dexcomSharePassword = "password"
        defaults.dexcomShareRegion = .global
        XCTAssertEqual(status(.dexcomShare, sessionStatus: .loggedOut).state, .loginRequired)
        XCTAssertEqual(status(.dexcomShare, sessionStatus: .loggingIn).state, .checking)
    }

    func testConnectionTimestampStatesAreDeterministic() {
        defaults.dexcomShareAccountName = "account"
        defaults.dexcomSharePassword = "password"
        defaults.dexcomShareRegion = .global

        defaults.timeStampOfLastFollowerConnection = now.addingTimeInterval(-60)
        XCTAssertEqual(status(.dexcomShare, sessionStatus: .loggedIn).state, .connected)

        let interval = TimeInterval(FollowerDataSourceType.dexcomShare.secondsUntilFollowerDisconnectWarning)
        defaults.timeStampOfLastFollowerConnection = now.addingTimeInterval(-interval - 1)
        XCTAssertEqual(status(.dexcomShare, sessionStatus: .loggedIn).state, .stale)

        defaults.timeStampOfLastFollowerConnection = .distantPast
        XCTAssertEqual(status(.dexcomShare, sessionStatus: .loggedIn).state, .failed)
    }

    func testMedtrumCaregiverRequiresPatientSelection() {
        defaults.medtrumEasyViewEmail = "user@example.com"
        defaults.medtrumEasyViewPassword = "password"
        defaults.medtrumEasyViewUserType = "M"
        defaults.medtrumEasyViewSelectedPatientUid = 0
        XCTAssertEqual(status(.medtrumEasyView, sessionStatus: .loggedIn).state, .selectPatient)

        defaults.medtrumEasyViewSelectedPatientUid = 123
        XCTAssertEqual(status(.medtrumEasyView, sessionStatus: .loggedIn).state, .checking)
    }

    @MainActor
    func testFollowerEnumRawValuesAndFactoryCoverageRemainExhaustive() {
        XCTAssertEqual(FollowerDataSourceType.allCases.map(\.rawValue), Array(0 ... 6))
        for source in FollowerDataSourceType.allCases {
            let screen = FollowerSettingsScreenFactory.make(source: source, actions: .none)
            XCTAssertEqual(screen.title, source.description)
        }
    }

    func testHiddenRussiaSelectionFallsBackWithoutChangingStoredRawValues() {
        let enabled = FollowerDataSourceType.allCasesForList.filter { $0 != .libreLinkUpRussia }
        XCTAssertEqual(FollowerDataSourceType.libreLinkUpRussia.rawValue, 2)
        XCTAssertEqual(
            FollowerDataSourceType.validatedSelection(storedRawValue: 2, enabledCases: enabled),
            .nightscout
        )
    }

    func testOSAidSharingPoliciesAreSourceAware() {
        let blockedDirectSources: Set<CGMTransmitterType> = [.medtrumTouchCareNano, .Libre2Gen2]
        XCTAssertEqual(FollowerDataSourceType.medtrumEasyView.osAidSharingPolicy, .requiresExplicitConsent)

        for transmitter in CGMTransmitterType.allCases {
            let expected: OSAidSharingPolicy = blockedDirectSources.contains(transmitter) ? .blocked : .allowed
            XCTAssertEqual(transmitter.osAidSharingPolicy, expected, transmitter.rawValue)
        }

        for follower in FollowerDataSourceType.allCases where follower != .medtrumEasyView {
            XCTAssertEqual(follower.osAidSharingPolicy, .allowed)
        }
    }

    func testDirectMedtrumIsBlockedWithoutChangingStoredTarget() {
        defaults.loopShareType = .trio
        defaults.isMaster = true
        defaults.cgmTransmitterTypeAsString = CGMTransmitterType.medtrumTouchCareNano.rawValue
        defaults.enableLatestReadingSmoothing = true
        defaults.loopShareSmoothedLatestReading = true

        XCTAssertEqual(defaults.activeOSAidSharingPolicy, .blocked)
        XCTAssertFalse(defaults.canConfigureOSAidSharing)
        XCTAssertFalse(defaults.canPublishOSAidData)
        XCTAssertEqual(defaults.loopShareType, .trio)
    }

    func testEasyViewRequiresConsentAndAllowsLatestReadingSmoothingConsent() {
        defaults.loopShareType = .trio
        defaults.isMaster = false
        defaults.followerDataSourceType = .medtrumEasyView
        defaults.enableLatestReadingSmoothing = true

        XCTAssertEqual(defaults.activeOSAidSharingPolicy, .requiresExplicitConsent)
        XCTAssertTrue(defaults.canConfigureOSAidSharing)
        XCTAssertFalse(defaults.canPublishOSAidData)

        defaults.loopShareMedtrumNano = true
        defaults.loopShareSmoothedLatestReading = true

        XCTAssertTrue(defaults.canPublishOSAidData)
        XCTAssertTrue(defaults.loopShareSmoothedLatestReading)
    }

    func testLiveSmoothingStrengthPreservesExistingConsentUntilTurnedOff() {
        defaults.loopShareType = .trio
        defaults.isMaster = false
        defaults.followerDataSourceType = .dexcomShare
        XCTAssertEqual(defaults.latestReadingSmoothingMode, .off)

        defaults.enableLatestReadingSmoothing = true
        XCTAssertEqual(defaults.latestReadingSmoothingMode, .medium)
        defaults.loopShareSmoothedLatestReading = true
        defaults.latestReadingSmoothingMode = .light
        XCTAssertEqual(defaults.latestReadingSmoothingMode, .light)
        XCTAssertTrue(defaults.loopShareSmoothedLatestReading)
        defaults.latestReadingSmoothingMode = .strong
        XCTAssertEqual(defaults.latestReadingSmoothingMode, .strong)
        XCTAssertTrue(defaults.loopShareSmoothedLatestReading)

        defaults.latestReadingSmoothingMode = .off
        XCTAssertFalse(defaults.enableLatestReadingSmoothing)
        XCTAssertFalse(defaults.loopShareSmoothedLatestReading)
        defaults.latestReadingSmoothingMode = .light
        XCTAssertFalse(defaults.loopShareSmoothedLatestReading)
    }

    func testPreviousReadingSmoothingDoesNotGrantLatestSharingConsent() {
        defaults.loopShareType = .trio
        defaults.enableSmoothing = true
        defaults.set(true, forKey: "loopShareSmoothedData")
        defaults.loopShareSmoothedLatestReading = true
        XCTAssertFalse(defaults.loopShareSmoothedLatestReading)

        defaults.enableLatestReadingSmoothing = true
        XCTAssertFalse(defaults.loopShareSmoothedLatestReading)
        defaults.loopShareSmoothedLatestReading = true
        XCTAssertTrue(defaults.loopShareSmoothedLatestReading)
        defaults.enableLatestReadingSmoothing = false
        defaults.enableLatestReadingSmoothing = true
        XCTAssertFalse(defaults.loopShareSmoothedLatestReading)

        defaults.loopShareSmoothedLatestReading = true
        defaults.loopShareType = .loop
        XCTAssertFalse(defaults.loopShareSmoothedLatestReading)
    }

    func testLiveSmoothingStateAndSharingConsentAreExcludedFromBackups() {
        for key in [UserDefaults.Key.enableLatestReadingSmoothing.rawValue,
                    UserDefaults.Key.loopShareSmoothedLatestReading.rawValue,
                    UserDefaults.Key.loopShareLiveReadings.rawValue,
                    LatestReadingSmoothing.stateKey,
                    NightscoutSyncManager.historicalBgQueueKey] {
            XCTAssertFalse(BackupService.isPortableSetting(key), key)
        }
    }

    @MainActor
    func testSmoothedLatestSharingRequiresConfirmationAndShowsWarning() throws {
        try withTemporaryStandardDefaults { standard in
            standard.loopShareType = .trio
            standard.isMaster = true
            standard.cgmTransmitterTypeAsString = nil
            standard.enableLatestReadingSmoothing = true

            let model = SettingsViewDevelopmentSettingsViewModel(rowGroup: .osAidLoopShare)
            let row = try XCTUnwrap(model.settingsRows(sectionID: 0).first { $0.id == "developer.loopShareSmoothedLatestReading" })
            guard case let .toggle(isOn, setIsOn, confirmation)? = row.control else {
                return XCTFail("Smoothed latest reading must have a confirmation toggle")
            }
            XCTAssertFalse(isOn())
            XCTAssertNotNil(confirmation?(true))
            XCTAssertNil(confirmation?(false))
            XCTAssertFalse(isOn())
            setIsOn(true)
            XCTAssertTrue(isOn())

            let section = model.settingsSection(sectionID: 0)
            XCTAssertEqual(section.footer, Texts_SettingsView.loopShareSmoothedLatestReadingEnabledMessage)
            XCTAssertEqual(section.footerIndicator?.symbolName, "exclamationmark.triangle.fill")
        }
    }

    func testUnconfiguredDirectAndOtherSourcesRemainAllowed() {
        defaults.loopShareType = .loop
        defaults.isMaster = true
        defaults.cgmTransmitterTypeAsString = nil

        XCTAssertEqual(defaults.activeOSAidSharingPolicy, .allowed)
        XCTAssertTrue(defaults.canConfigureOSAidSharing)
        XCTAssertTrue(defaults.canPublishOSAidData)

        defaults.isMaster = false
        for follower in FollowerDataSourceType.allCases where follower != .medtrumEasyView {
            defaults.followerDataSourceType = follower
            XCTAssertTrue(defaults.canPublishOSAidData, "Expected \(follower) to remain allowed")
        }
    }

    @MainActor
    func testDirectMedtrumDisablesOSAidRowsAndShowsDisabledDetail() {
        withTemporaryStandardDefaults { standard in
            standard.loopShareType = .trio
            standard.isMaster = true
            standard.cgmTransmitterTypeAsString = CGMTransmitterType.medtrumTouchCareNano.rawValue
            standard.enableLatestReadingSmoothing = true

            let rows = SettingsViewDevelopmentSettingsViewModel(rowGroup: .osAidLoopShare).settingsRows(sectionID: 0)
            guard let targetRow = rows.first(where: { $0.id == "developer.loopShareType" }) else {
                return XCTFail("OS-AID target row was missing")
            }

            XCTAssertEqual(targetRow.detail, Texts_Common.disabled)
            XCTAssertFalse(targetRow.isEnabled)
            XCTAssertNil(targetRow.control)
            XCTAssertNil(rows.first { $0.id == "developer.loopDelay" })
            XCTAssertEqual(rows.first { $0.id == "developer.loopShareMedtrumNano" }?.isVisible, false)
            XCTAssertEqual(rows.first { $0.id == "developer.loopShareSmoothedLatestReading" }?.isVisible, false)
        }
    }

    @MainActor
    func testCareLinkVersionFollowsLibreLinkUpAndSharesItsFormatRules() throws {
        try withTemporaryStandardDefaults { standard in
            standard.showDeveloperSettings = true
            standard.careLinkVersion = ConstantsCareLink.carePartnerAppVersionDefault

            let model = SettingsViewDevelopmentSettingsViewModel(rowGroup: .advancedOptions)
            let rows = model.settingsRows(sectionID: 0)
            let libreIndex = try XCTUnwrap(rows.firstIndex { $0.id == "developer.libreLinkUpVersion" })
            let careLinkIndex = try XCTUnwrap(rows.firstIndex { $0.id == "developer.careLinkVersion" })

            XCTAssertEqual(careLinkIndex, libreIndex + 1)
            XCTAssertEqual(rows[careLinkIndex].title, Texts_SettingsView.careLinkVersion)
            XCTAssertEqual(rows[careLinkIndex].detail, ConstantsCareLink.carePartnerAppVersionDefault)
            XCTAssertTrue(model.checkFollowerVersionFormat(for: "3.8.0"))
            XCTAssertTrue(model.checkFollowerVersionFormat(for: "12.345.6789"))
            XCTAssertFalse(model.checkFollowerVersionFormat(for: "3.8"))
            XCTAssertFalse(model.checkFollowerVersionFormat(for: "3.8.x"))
            XCTAssertFalse(model.checkFollowerVersionFormat(for: "3.8.0.1"))
            XCTAssertFalse(model.checkFollowerVersionFormat(for: "3..0"))
            XCTAssertFalse(model.checkFollowerVersionFormat(for: " 3.8.0"))
            XCTAssertFalse(model.checkFollowerVersionFormat(for: "٣.٨.٠"))
        }
    }

    @MainActor
    func testWatchContactClearsOldPhoneMetadataWithoutRewindingNewerContact() throws {
        try withTemporaryStandardDefaults { standard in
            standard.loopShareType = .trio
            standard.isMaster = true
            standard.cgmTransmitterTypeAsString = CGMTransmitterType.dexcom.rawValue
            let suite = try XCTUnwrap(UserDefaults(suiteName: standard.loopShareType.sharedUserDefaultsSuiteName))
            let keys = ["latestReadings", XDripCGMMetadataEnvelope.appGroupKey]
            let previous = keys.map { ($0, suite.object(forKey: $0)) }
            defer {
                for (key, value) in previous {
                    if let value { suite.set(value, forKey: key) }
                    else { suite.removeObject(forKey: key) }
                }
            }
            let now = Date()
            let glucoseAt = now.addingTimeInterval(-60)
            let readings: [[String: Any]] = [["DT": "/Date(\(Int64(glucoseAt.timeIntervalSince1970 * 1000)))/", "Value": 123.0]]
            standard.readingsStoredInSharedUserDefaultsAsDictionary = readings
            let data = try LoopManager.encodeLegacyReadings(readings)
            suite.set(data, forKey: "latestReadings")
            let manager = LoopManager(coreDataManager: CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName),
                activeSensorIsAnubisProvider: { false }, metadataContextProvider: {
                    XDripCGMMetadataContext(activeSensor: nil, transmitter: nil, sensorHealthIssue: nil,
                        hasInitialCalibration: nil, lastCalibrationAt: nil, dexcomAlgorithmState: nil, libreSensorState: nil)
                })
            func metadata() throws -> XDripCGMMetadataEnvelope {
                try JSONDecoder().decode(XDripCGMMetadataEnvelope.self,
                    from: XCTUnwrap(suite.data(forKey: XDripCGMMetadataEnvelope.appGroupKey)))
            }
            // This is the stuck condition: the reading is fresh but Trio sees the old
            // iPhone contact. A Watch acquisition must update that independent clock.
            manager.shareMetadata(lastCommunicationAt: now.addingTimeInterval(-3600))
            let old = try metadata()
            XCTAssertGreaterThan(now.timeIntervalSince1970 - (try XCTUnwrap(old.source?.lastCommunicationAt)), 12 * 60)
            XCTAssertEqual(try XCTUnwrap(old.latestData?.glucoseAt), glucoseAt.timeIntervalSince1970, accuracy: 0.001)
            let watchAcquisition = now.addingTimeInterval(-30)
            manager.shareMetadata(lastCommunicationAt: watchAcquisition)
            XCTAssertEqual(try XCTUnwrap(metadata().source?.lastCommunicationAt), watchAcquisition.timeIntervalSince1970)

            // Buffered Watch history may arrive after live contact from either collector.
            // It must not restore a stale timestamp or replace the shared glucose array.
            manager.shareMetadata(lastCommunicationAt: now.addingTimeInterval(-1800))
            XCTAssertEqual(try XCTUnwrap(metadata().source?.lastCommunicationAt), watchAcquisition.timeIntervalSince1970)
            let phoneContact = now.addingTimeInterval(-5)
            manager.shareMetadata(lastCommunicationAt: phoneContact)
            manager.shareMetadata(lastCommunicationAt: watchAcquisition)
            XCTAssertEqual(try XCTUnwrap(metadata().source?.lastCommunicationAt), phoneContact.timeIntervalSince1970)
            XCTAssertEqual(suite.data(forKey: "latestReadings"), data)

            // Fresh communication does not mean a stopped sensor has recovered.
            manager.shareMetadata(lastCommunicationAt: now, sensorState: "stopped")
            XCTAssertEqual(try metadata().sensor?.state, "stopped")
        }
    }

    @MainActor
    func testSharedLatestValueStaysStableAsTheReadingAgesIntoHistory() throws {
        try withTemporaryStandardDefaults { standard in
            standard.loopShareType = .trio
            standard.isMaster = false
            standard.followerDataSourceType = .dexcomShare
            standard.postProcessingStartTimeStamp = nil
            standard.enableLatestReadingSmoothing = true
            let legacyDelayDefaults = ["loopDelaySchedule", "loopDelayValueInMinutes"]
            let previousDelay = legacyDelayDefaults.map { ($0, standard.object(forKey: $0)) }
            standard.set("0", forKey: legacyDelayDefaults[0])
            standard.set("20", forKey: legacyDelayDefaults[1])
            defer { for (key, value) in previousDelay { standard.set(value, forKey: key) } }
            let suite = try XCTUnwrap(UserDefaults(suiteName: standard.loopShareType.sharedUserDefaultsSuiteName))
            let keys = ["latestReadings", XDripCGMMetadataEnvelope.appGroupKey]
            let previous = keys.map { ($0, suite.object(forKey: $0)) }
            defer {
                for (key, value) in previous { suite.set(value, forKey: key) }
            }

            let core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
            let manager = LoopManager(coreDataManager: core, activeSensorIsAnubisProvider: { false }, metadataContextProvider: {
                XDripCGMMetadataContext(activeSensor: nil, transmitter: nil, sensorHealthIssue: nil,
                    hasInitialCalibration: nil, lastCalibrationAt: nil, dexcomAlgorithmState: nil,
                    libreSensorState: nil)
            })
            let now = Date()
            func reading(_ value: Double, minutesAgo: Double) -> BgReading {
                let reading = BgReading(timeStamp: now.addingTimeInterval(-TimeInterval.minutes(minutesAgo)), sensor: nil,
                                        calibration: nil, rawData: value, deviceName: nil,
                                        nsManagedObjectContext: core.mainManagedObjectContext)
                reading.calculatedValue = value
                return reading
            }
            func sharedValues() throws -> [Int] {
                let data = try XCTUnwrap(suite.data(forKey: "latestReadings"))
                let readings = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
                return try readings.map { try XCTUnwrap($0["Value"] as? Int) }
            }

            let historical = reading(106, minutesAgo: 11)
            historical.smoothedValue = 110
            let latest = reading(130, minutesAgo: 6)
            let oldState = LatestReadingSmoothing.liveState
            defer { LatestReadingSmoothing.liveState = oldState }
            LatestReadingSmoothing.liveState = .init(readingID: latest.id, smoothedValue: 122)
            XCTAssertTrue(core.saveChangesSynchronously())
            manager.share()
            XCTAssertEqual(try sharedValues(), [130, 106])
            let data = try XCTUnwrap(suite.data(forKey: "latestReadings"))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            let latestTimestamp = Int64(floor(latest.timeStamp.timeIntervalSince1970) * 1000)
            XCTAssertEqual(payload.first?["ST"] as? String, "/Date(\(latestTimestamp))/")

            standard.loopShareSmoothedLatestReading = true
            manager.share()
            XCTAssertEqual(try sharedValues(), [122, 106])

            LatestReadingSmoothing.liveState = .init(readingID: latest.id, smoothedValue: 126)
            manager.share()
            XCTAssertEqual(try sharedValues(), [126, 106])

            latest.smoothedValue = 119
            let next = reading(132, minutesAgo: 1)
            LatestReadingSmoothing.liveState = .init(readingID: next.id, smoothedValue: nil)
            XCTAssertTrue(core.saveChangesSynchronously())
            manager.share()
            XCTAssertEqual(try sharedValues(), [132, 126, 106])

            standard.loopShareSmoothedLatestReading = false
            manager.share()
            XCTAssertEqual(try sharedValues(), [132, 130, 106])
        }
    }

    @MainActor
    func testBlockedShareClearsPublishedDataAndRememberedLiveValues() throws {
        try withTemporaryStandardDefaults { standard in
            standard.loopShareType = .trio
            standard.isMaster = true
            standard.cgmTransmitterTypeAsString = CGMTransmitterType.medtrumTouchCareNano.rawValue

            let suiteName = try XCTUnwrap(standard.loopShareType.sharedUserDefaultsSuiteName.toNilIfLength0())
            let sharedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            let sharedKeys = [
                "latestReadings",
                XDripCGMMetadataEnvelope.appGroupKey,
                "cgmTransmitterDeviceAddress",
                "cgmTransmitter_CBUUID_Service",
                "cgmTransmitter_CBUUID_Receive"
            ]
            let previousSharedValues = sharedKeys.map { ($0, sharedDefaults.object(forKey: $0)) }
            defer {
                for (key, value) in previousSharedValues {
                    if let value {
                        sharedDefaults.set(value, forKey: key)
                    } else {
                        sharedDefaults.removeObject(forKey: key)
                    }
                }
            }

            sharedDefaults.set(Data("readings".utf8), forKey: "latestReadings")
            sharedDefaults.set(Data("metadata".utf8), forKey: XDripCGMMetadataEnvelope.appGroupKey)
            sharedDefaults.set("address", forKey: "cgmTransmitterDeviceAddress")
            sharedDefaults.set("service", forKey: "cgmTransmitter_CBUUID_Service")
            sharedDefaults.set("receive", forKey: "cgmTransmitter_CBUUID_Receive")
            standard.readingsStoredInSharedUserDefaultsAsDictionary = [["Value": 123.0]]

            let coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
            let loopManager = LoopManager(
                coreDataManager: coreDataManager,
                activeSensorIsAnubisProvider: { false },
                metadataContextProvider: {
                    XDripCGMMetadataContext(
                        activeSensor: nil,
                        transmitter: nil,
                        sensorHealthIssue: nil,
                        hasInitialCalibration: nil,
                        lastCalibrationAt: nil,
                        dexcomAlgorithmState: nil,
                        libreSensorState: nil
                    )
                }
            )
            standard.set(["test-reading": 123.0], forKey: UserDefaults.Key.loopShareLiveReadings.rawValue)

            loopManager.share()

            XCTAssertNil(standard.object(forKey: UserDefaults.Key.loopShareLiveReadings.rawValue))
            XCTAssertNil(standard.readingsStoredInSharedUserDefaultsAsDictionary)
            for key in sharedKeys {
                XCTAssertNil(sharedDefaults.object(forKey: key), "Expected \(key) to be removed")
            }
        }
    }

    func testAutomaticBasalRenderingDefaultsToDeliveredDoses() {
        XCTAssertEqual(defaults.automaticBasalRenderingStyle, .deliveredDoses)
        defaults.automaticBasalRenderingStyle = .simulatedTempBasals
        XCTAssertEqual(defaults.automaticBasalRenderingStyle, .simulatedTempBasals)
    }

    // MARK: - Service status

    func testOperationalPayloadDecodingAndResponseValidation() {
        let nightscout = Data(#"{"status":"ok"}"#.utf8)
        XCTAssertEqual(
            FollowerServiceStatusMonitor.decode(source: .nightscout, data: nightscout, httpStatus: 200),
            .available
        )
        XCTAssertEqual(FollowerOperationalStatus.available.title, Texts_SettingsView.followerOperational)

        let statusPage = Data(#"{"status":{"indicator":"minor","description":"Partial outage"}}"#.utf8)
        XCTAssertEqual(
            FollowerServiceStatusMonitor.decode(source: .dexcomShare, data: statusPage, httpStatus: 200),
            .degraded
        )
        XCTAssertEqual(
            FollowerServiceStatusMonitor.decode(source: .libreLinkUp, data: Data("bad json".utf8), httpStatus: 200),
            .fetchError
        )
        XCTAssertEqual(
            FollowerServiceStatusMonitor.decode(source: .dexcomShare, data: statusPage, httpStatus: 503),
            .fetchError
        )

        defaults.nightscoutUrl = "not a URL"
        XCTAssertNil(FollowerServiceStatusMonitor.statusURL(source: .nightscout, defaults: defaults))
    }

    func testManualLogoutOverridesOldSuccessfulConnection() {
        defaults.dexcomShareAccountName = "account"
        defaults.dexcomSharePassword = "password"
        defaults.dexcomShareRegion = .global
        defaults.timeStampOfLastFollowerConnection = now.addingTimeInterval(-60)
        defaults.dexcomShareManuallyLoggedOut = true

        XCTAssertEqual(status(.dexcomShare, sessionStatus: .loggedIn).state, .loginRequired)
    }

    // MARK: - Child screens

    @MainActor
    func testNightscoutChildContainsConnectionAliasAndServerStatus() {
        let screen = NightscoutFollowerSettingsScreen.make()
        let ids = screenRowIDs(screen)
        XCTAssertEqual(
            ids,
            ["nightscout.connection.banner", "nightscout.profile.alias", "nightscout.server.status"]
        )
        XCTAssertFalse(ids.contains { $0.hasPrefix("nightscout.account") || $0.contains("test") })
    }

    @MainActor
    func testCareLinkChildExposesAutomaticBasalRenderingChoice() {
        let screen = CareLinkFollowerSettingsScreen.make()
        XCTAssertTrue(screenRowIDs(screen).contains("careLink.automaticBasalRenderingStyle"))
    }

    @MainActor
    func testAutodetectedRegionsLiveInProfile() {
        let libre = LibreLinkUpFollowerSettingsScreen.make(
            source: .libreLinkUp,
            actions: .none
        )
        let dexcom = DexcomShareFollowerSettingsScreen.make(actions: .none)
        let libreIDs = screenRowIDs(libre)
        let dexcomIDs = screenRowIDs(dexcom)

        XCTAssertFalse(libreIDs.contains("libreLinkUp.account.region"))
        XCTAssertTrue(libreIDs.contains("libreLinkUp.profile.region"))
        XCTAssertFalse(dexcomIDs.contains("dexcomShare.account.region"))
        XCTAssertTrue(dexcomIDs.contains("dexcomShare.profile.region"))
    }

    @MainActor
    func testLoginRowAndLogoutToolbarFollowRealSessionState() {
        let previousStatus = FollowerSessionState.shared.status(for: .dexcomShare)
        defer { FollowerSessionState.shared.update(previousStatus, for: .dexcomShare) }
        FollowerSessionState.shared.update(.loggedOut, for: .dexcomShare)
        XCTAssertNotNil(FollowerSettingsRows.loginRow(id: "login", source: .dexcomShare, hasCredentials: true, action: {}))
        let actions = FollowerSettingsRows.accountToolbarActions(source: .dexcomShare, logOut: {})
        XCTAssertFalse(actions[0].isEnabled())

        FollowerSessionState.shared.update(.loggingIn, for: .dexcomShare)
        XCTAssertNil(FollowerSettingsRows.loginRow(id: "login", source: .dexcomShare, hasCredentials: true, action: {}))
        XCTAssertFalse(actions[0].isEnabled())

        FollowerSessionState.shared.update(.loggedIn, for: .dexcomShare)
        XCTAssertNil(FollowerSettingsRows.loginRow(id: "login", source: .dexcomShare, hasCredentials: true, action: {}))
        XCTAssertTrue(actions[0].isEnabled())
    }

    @MainActor
    func testCareLinkConditionalLoginAndPatientRows() {
        let previousSnapshot = CareLinkAccountState.shared.snapshot
        let previousUsername = UserDefaults.standard.careLinkUsername
        let previousPassword = UserDefaults.standard.careLinkPassword
        defer {
            CareLinkAccountState.shared.update { $0 = previousSnapshot }
            UserDefaults.standard.careLinkUsername = previousUsername
            UserDefaults.standard.careLinkPassword = previousPassword
        }
        UserDefaults.standard.careLinkUsername = "user"
        UserDefaults.standard.careLinkPassword = "password"

        CareLinkAccountState.shared.update { $0 = CareLinkStatusSnapshot(status: .loginRequired) }
        let loggedOutRows = screenRows(CareLinkFollowerSettingsScreen.make())
        XCTAssertTrue(loggedOutRows.contains { $0.id == "careLink.connection.login" })
        XCTAssertEqual(loggedOutRows.first { $0.id == "careLink.patient" }?.detail, "-")

        let singlePatient = CareLinkPatient(id: "1", username: "one", firstName: "One", lastName: nil)
        CareLinkAccountState.shared.update {
            $0 = CareLinkStatusSnapshot(status: .active, patients: [singlePatient], selectedPatientID: "1")
        }
        let singlePatientRow = screenRows(CareLinkFollowerSettingsScreen.make()).first { $0.id == "careLink.patient" }
        XCTAssertEqual(singlePatientRow?.detail, "One")
        XCTAssertNil(singlePatientRow?.control)

        let patients = [
            CareLinkPatient(id: "1", username: "one", firstName: "One", lastName: nil),
            CareLinkPatient(id: "2", username: "two", firstName: "Two", lastName: nil)
        ]
        CareLinkAccountState.shared.update {
            $0 = CareLinkStatusSnapshot(status: .active, patients: patients, selectedPatientID: "1")
        }
        let activeScreen = CareLinkFollowerSettingsScreen.make()
        XCTAssertFalse(screenRowIDs(activeScreen).contains("careLink.connection.login"))
        let patientRow = screenRows(activeScreen).first { $0.id == "careLink.patient" }
        guard case .menuWithSelectionTitle? = patientRow?.control else {
            return XCTFail("Multiple CareLink patients should use the selectable Profile row")
        }
    }

    // MARK: - Parent screen

    func testFollowerParentContainsOnlySourceAndStatusRows() {
        let standard = UserDefaults.standard
        let previousMaster = standard.isMaster
        let previousSource = standard.followerDataSourceType
        defer {
            standard.isMaster = previousMaster
            standard.followerDataSourceType = previousSource
        }

        standard.isMaster = false
        for source in [FollowerDataSourceType.careLink, .calendar, .dexcomShare] {
            standard.followerDataSourceType = source
            let model = SettingsViewDataSourceSettingsViewModel(coreDataManager: nil)
            let sections = model.settingsSections(sectionIDBase: 0)
            XCTAssertEqual(
                sections[1].rows.filter(\.isVisible).map(\.id),
                ["dataSource.followerDataSource", "dataSource.followerStatus"]
            )
        }
    }

    func testKeepAlivePickerPairsEachDescriptionWithItsSymbol() {
        let standard = UserDefaults.standard
        let previousMaster = standard.isMaster
        let previousKeepAliveType = standard.followerBackgroundKeepAliveType
        defer {
            standard.isMaster = previousMaster
            standard.followerBackgroundKeepAliveType = previousKeepAliveType
        }

        standard.isMaster = false
        standard.followerBackgroundKeepAliveType = .normal

        let model = SettingsViewDataSourceSettingsViewModel(coreDataManager: nil)
        let keepAliveRow = model.settingsSections(sectionIDBase: 0)[0].rows.first {
            $0.id == "dataSource.followerKeepAlive"
        }
        guard case let .menu(options, _)? = keepAliveRow?.control else {
            return XCTFail("Keep-alive row did not expose its menu options")
        }

        let menuOptions = options()
        XCTAssertEqual(menuOptions.map(\.title), FollowerBackgroundKeepAliveType.allCases.map(\.description))
        XCTAssertEqual(menuOptions.map(\.symbolName), ["d.circle", "n.circle", "a.circle", "c.circle", "heart.circle"])
        XCTAssertEqual(menuOptions.filter(\.isSelected).map(\.symbolName), ["n.circle"])
    }

    func testSourcePickerClearsConnectionTimestampWithoutDeletingCredentials() {
        let standard = UserDefaults.standard
        let previousMaster = standard.isMaster
        let previousSource = standard.followerDataSourceType
        let previousTimestamp = standard.timeStampOfLastFollowerConnection
        let previousUsername = standard.dexcomShareAccountName
        defer {
            standard.isMaster = previousMaster
            standard.followerDataSourceType = previousSource
            standard.timeStampOfLastFollowerConnection = previousTimestamp
            standard.dexcomShareAccountName = previousUsername
        }

        standard.isMaster = false
        standard.followerDataSourceType = .nightscout
        standard.timeStampOfLastFollowerConnection = now
        standard.dexcomShareAccountName = "retained account"

        let model = SettingsViewDataSourceSettingsViewModel(coreDataManager: nil)
        let sourceRow = model.settingsSections(sectionIDBase: 0)[1].rows[0]
        guard case let .menu(_, selectOption)? = sourceRow.control,
              let dexcomIndex = FollowerDataSourceType.allEnabledCases.firstIndex(of: .dexcomShare) else {
            return XCTFail("Follower source row did not expose its typed menu action")
        }
        selectOption?(dexcomIndex)

        XCTAssertEqual(standard.followerDataSourceType, .dexcomShare)
        XCTAssertNil(standard.timeStampOfLastFollowerConnection)
        XCTAssertEqual(standard.dexcomShareAccountName, "retained account")
    }

    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func status(
        _ source: FollowerDataSourceType,
        sessionStatus: FollowerSessionStatus? = nil
    ) -> FollowerConnectionPresentation {
        FollowerConnectionPresentation.resolve(
            source: source,
            defaults: defaults,
            now: now,
            sessionStatus: sessionStatus
        )
    }

    @MainActor
    private func screenRows(_ screen: SettingsScreen) -> [SettingsRow] {
        let presenter = SettingsActionPresenter(router: SettingsRouter())
        return screen.makeSections(presenter).flatMap { $0.section().rows.filter(\.isVisible) }
    }

    @MainActor
    private func screenRowIDs(_ screen: SettingsScreen) -> [String] {
        screenRows(screen).map(\.id)
    }

    private func withTemporaryStandardDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let standard = UserDefaults.standard
        let keys: [UserDefaults.Key] = [
            .isMaster,
            .followerDataSourceType,
            .transmitterTypeAsString,
            .loopShareType,
            .loopShareSmoothedLatestReading,
            .loopShareMedtrumNano,
            .enableSmoothing,
            .enableLatestReadingSmoothing,
            .loopShareLiveReadings,
            .postProcessingStartTimeStamp,
            .readingsStoredInSharedUserDefaultsAsDictionary
        ]
        let previousValues = keys.map { ($0.rawValue, standard.object(forKey: $0.rawValue)) }
        defer {
            for (key, value) in previousValues {
                if let value {
                    standard.set(value, forKey: key)
                } else {
                    standard.removeObject(forKey: key)
                }
            }
        }

        try body(standard)
    }
}
