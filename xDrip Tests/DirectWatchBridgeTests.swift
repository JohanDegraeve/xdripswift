//
//  DirectWatchBridgeTests.swift
//  xdripTests
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
import CoreData
import Security
import CryptoKit
import SwiftUI
#if canImport(xdrip)
@testable import xdrip
#endif

final class DirectWatchBridgeTests: XCTestCase {

    @MainActor func testLegacyG7WatchTargetMigratesAfterVerificationAndPreservesSlot() {
        let defaults = UserDefaults.standard
        let previousName = defaults.activeSensorTransmitterId
        defer { defaults.activeSensorTransmitterId = previousName }
        let core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let context = core.mainManagedObjectContext
        let peripheral = BLEPeripheral(context: context)
        let g7 = DexcomG7(context: context)
        peripheral.dexcomG7 = g7
        peripheral.shouldconnect = true
        peripheral.name = "DXCMZy"
        peripheral.transmitterId = ConstantsBluetoothPairing.dummyDexcomG7TypeTransmitterId
        g7.useOtherAppValue = false
        g7.sensorStartDate = start
        g7.sensorCode = "1234"
        var setup = DirectWatchConfiguration(transmitterID: "DX0000", slot: 3, isAnubis: false,
                                             sensorStartDate: start, isMgDl: true, low: 70, high: 180,
                                             family: .g7, pairingCode: "1234", deviceName: "Saved G7")

        defaults.activeSensorTransmitterId = "DXCMPj"
        XCTAssertNotNil(DirectWatchDexcomPhone.refreshConfiguration(&setup, peripherals: [peripheral], activeSensorStart: start, isMaster: true))
        XCTAssertTrue(setup.needsG7NameMigration)

        defaults.activeSensorTransmitterId = "DXCMZY"
        XCTAssertNil(DirectWatchDexcomPhone.refreshConfiguration(&setup, peripherals: [peripheral], activeSensorStart: start, isMaster: true))
        XCTAssertEqual(setup.transmitterID, "DXCMZy")
        XCTAssertEqual(setup.slot, 3)
        XCTAssertEqual(setup.deviceName, "Saved G7")
        XCTAssertEqual(setup.low, 70)
        XCTAssertEqual(setup.high, 180)
        XCTAssertNil(DirectWatchDexcomPhone.refreshConfiguration(&setup, peripherals: [peripheral], activeSensorStart: start, isMaster: true))
    }

    @MainActor func testG7WatchNameCaseRefreshPreservesPause() throws {
        let defaults = UserDefaults.standard
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let savedDefaults = defaults.persistentDomain(forName: domain)
        defer {
            if let savedDefaults { defaults.setPersistentDomain(savedDefaults, forName: domain) }
            else { defaults.removePersistentDomain(forName: domain) }
        }

        let saved = DirectWatchConfiguration(transmitterID: "DXCMZY", slot: 3, isAnubis: false,
                                             sensorStartDate: start, isMgDl: true, low: 70, high: 180,
                                             family: .g7, pairingCode: "1234")
        defaults.set(try JSONEncoder().encode(saved), forKey: DirectWatchSettings.configurationKey)
        DirectWatchSettings.pauseWatch(true)
        XCTAssertTrue(DirectWatchSettings.watchIsPaused)
        let previousControl = try XCTUnwrap(DirectWatchSettings.collectionControl)

        var refreshed = saved
        refreshed.transmitterID = "DXCMZy"
        DirectWatchSettings.saveSetup(DirectWatchPolicyControls.update(from: saved, to: refreshed))

        XCTAssertEqual(DirectWatchSettings.configuration?.transmitterID, "DXCMZy")
        XCTAssertEqual(DirectWatchSettings.configuration?.slot, saved.slot)
        XCTAssertTrue(DirectWatchSettings.watchIsPaused)
        let migratedControl = try XCTUnwrap(DirectWatchSettings.collectionControl)
        XCTAssertEqual(migratedControl.connection, refreshed.connectionIdentity)
        XCTAssertGreaterThan(migratedControl.revision, previousControl.revision)
    }

    func testPerServiceWatchOwnershipRoutesOnlyTheOwnedDestination() {
        XCTAssertTrue(DirectWatchUploadRouting.shouldOwnReading(enabled: true, configurationReady: true,
            queueHasCapacity: true, collectedAt: start, enabledSince: start))
        XCTAssertFalse(DirectWatchUploadRouting.shouldOwnReading(enabled: false, configurationReady: true,
            queueHasCapacity: true, collectedAt: start, enabledSince: start))
        XCTAssertFalse(DirectWatchUploadRouting.shouldOwnReading(enabled: true, configurationReady: false,
            queueHasCapacity: true, collectedAt: start, enabledSince: start))
        XCTAssertFalse(DirectWatchUploadRouting.shouldOwnReading(enabled: true, configurationReady: true,
            queueHasCapacity: false, collectedAt: start, enabledSince: start))
        XCTAssertFalse(DirectWatchUploadRouting.shouldOwnReading(enabled: true, configurationReady: true,
            queueHasCapacity: true, collectedAt: start.addingTimeInterval(-1), enabledSince: start))

        XCTAssertFalse(DirectWatchUploadRouting.shouldUploadFromPhone(service: .nightscout,
            watchNightscoutOwned: true, watchDexcomShareOwned: false))
        XCTAssertTrue(DirectWatchUploadRouting.shouldUploadFromPhone(service: .dexcomShare,
            watchNightscoutOwned: true, watchDexcomShareOwned: false))
        XCTAssertTrue(DirectWatchUploadRouting.shouldUploadFromPhone(service: .nightscout,
            watchNightscoutOwned: false, watchDexcomShareOwned: true))
        XCTAssertFalse(DirectWatchUploadRouting.shouldUploadFromPhone(service: .dexcomShare,
            watchNightscoutOwned: false, watchDexcomShareOwned: true))
        XCTAssertTrue(DirectWatchUploadRouting.shouldUploadFromPhone(service: .nightscout,
            watchNightscoutOwned: false, watchDexcomShareOwned: false))
        XCTAssertTrue(DirectWatchUploadRouting.shouldUploadFromPhone(service: .dexcomShare,
            watchNightscoutOwned: false, watchDexcomShareOwned: false))
    }

    func testNightscoutConfigurationChangesAndLegacyWatchReadingsDecodeUnowned() throws {
        let destination = try XCTUnwrap(DirectWatchNightscoutConfiguration.normalizedDestination("HTTPS://Example.COM/nightscout/"))
        XCTAssertEqual(destination, "https://example.com/nightscout")
        let first = DirectWatchNightscoutConfiguration(version: 1, revision: 1, enabled: true,
            destination: destination, schedule: "480", enabledSince: start)
        let changed = DirectWatchNightscoutConfiguration(version: 1, revision: 2, enabled: true,
            destination: "https://other.example", schedule: "480", enabledSince: start)
        XCTAssertNotEqual(first, changed)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let morning = try XCTUnwrap(calendar.date(bySettingHour: 7, minute: 59, second: 0, of: start))
        XCTAssertTrue(first.scheduleIsOn(at: morning, calendar: calendar))
        XCTAssertFalse(first.scheduleIsOn(at: morning.addingTimeInterval(60), calendar: calendar))

        let reading = watchUploadReading(at: start)
        let encoded = try JSONEncoder().encode(reading)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "watchNightscoutOwned")
        let decoded = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.watchNightscoutOwned)
        XCTAssertTrue(DirectWatchUploadRouting.shouldUploadFromPhone(service: .nightscout, watchNightscoutOwned: decoded.watchNightscoutOwned == true, watchDexcomShareOwned: decoded.watchDexcomShareOwned == true))
    }

    func testProviderConfigurationAndCredentialsUseSharedUploadPayloadKeys() {
        XCTAssertEqual(DirectWatchUploadSettings.enabledKey, "directWatch.cloudUploadEnabled")
        XCTAssertEqual(DirectWatchUploadSettings.nightscoutConfigurationKey, "directWatch.nightscoutConfiguration")
        XCTAssertEqual(DirectWatchUploadSettings.nightscoutCredentialsKey, "directWatch.nightscoutCredentials")
        XCTAssertEqual(DirectWatchUploadSettings.dexcomShareConfigurationKey, "directWatch.dexcomShareConfiguration")
        XCTAssertEqual(DirectWatchUploadSettings.dexcomShareCredentialsKey, "directWatch.dexcomShareCredentials")
        let configurationData = Data([1])
        let credentialsData = Data([2])
        let payload = DirectWatchCompatibility.outgoing([
            DirectWatchUploadSettings.nightscoutConfigurationKey: configurationData,
            DirectWatchUploadSettings.nightscoutCredentialsKey: credentialsData
        ])

        XCTAssertEqual(payload[DirectWatchUploadSettings.nightscoutConfigurationKey] as? Data, configurationData)
        XCTAssertEqual(payload[DirectWatchUploadSettings.nightscoutCredentialsKey] as? Data, credentialsData)
    }

    func testLibreWatchAdjustmentUsesEffectiveDatesAndKeepsTheNativeValueForSync() throws {
        var sample = DirectWatchBgReading(id: "sample", physicalSensorSessionId: "libre", timeStamp: start, mgDl: 75, overlapWindow: 30)
        let offset = GlucoseAdjustmentParameters(effectiveFrom: start, slope: 1, offsetInMgDl: -10, curveCenterInMgDl: 100)
        let curve = GlucoseAdjustmentParameters(effectiveFrom: start.addingTimeInterval(60), slope: 1.2, offsetInMgDl: 0, curveCenterInMgDl: 100)
        let snapshot = WatchCollectionAdjustment(adjustments: [offset, curve])
        XCTAssertTrue(snapshot.isValid)
        XCTAssertFalse(WatchCollectionAdjustment(adjustments: [curve, offset]).isValid)
        let earlier = DirectWatchBgReading(id: "backfill", physicalSensorSessionId: "libre", timeStamp: start.addingTimeInterval(-60), mgDl: 75, overlapWindow: 30)
        XCTAssertNil(snapshot.result(for: earlier).adjustedValue)
        let later = DirectWatchBgReading(id: "later", physicalSensorSessionId: "libre", timeStamp: start.addingTimeInterval(60), mgDl: 75, overlapWindow: 30)
        XCTAssertEqual(snapshot.result(for: later).adjustedValue, 70)
        sample.watchAdjustment = snapshot.result(for: sample)
        XCTAssertEqual(sample.effectiveGlucoseInMgDl, 65)
        XCTAssertEqual(DirectWatchAlertPolicy.glucoseAlert(value: sample.effectiveGlucoseInMgDl, measuredAt: start, now: start,
            urgent: nil, low: .init(startMinute: 0, threshold: 70), urgentEnabled: false, lowEnabled: true,
            lastUrgent: nil, lastLow: nil), .low)
        let payload = try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch([sample]))
        let restored = try XCTUnwrap(JSONDecoder().decode([DirectWatchBgReading].self, from: payload).first)
        XCTAssertEqual(restored.mgDl, 75)
        XCTAssertEqual(restored.watchAdjustment, sample.watchAdjustment)
        XCTAssertEqual(restored.effectiveGlucoseInMgDl, 65)
        let combined = GlucoseAdjustmentParameters(effectiveFrom: start, slope: 1.75, offsetInMgDl: -50, curveCenterInMgDl: 100)
        XCTAssertEqual(combined.adjustedGlucose(75, boundsToLibreRange: true), 39)
        XCTAssertEqual(combined.adjustedGlucose(600, boundsToLibreRange: true), 600)
        XCTAssertEqual(combined.adjustedGlucose(150, boundsToLibreRange: true), 137.5)
    }

    private func adjustedLibreUploadReading() -> DirectWatchBgReading {
        .init(id: "libre-reading", physicalSensorSessionId: "libre", timeStamp: start, mgDl: 75,
              overlapWindow: 30, watchCollectedAt: start, watchAdjustment: .init(adjustedValue: 65, offsetInMgDl: -10))
    }

    func testLibreWatchAdjustmentNeedsValidStartSettingsAndAdvertisesSupportOnReady() throws {
        typealias Request = DirectWatchMessages.GrantRequest
        let id = libreShareGrant()
        let ready = try Request(action: .ready, id: id, profile: Data([1]))
        let readyReply = ready.reply(after: .ready(id))
        XCTAssertTrue(ready.confirmsWatchAdjustmentSupport(in: readyReply))
        let (key, data) = try XCTUnwrap(readyReply.first)
        var legacyReceipt = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data as? Data)) as? [String: Any])
        legacyReceipt.removeValue(forKey: "watchAdjustmentVersion")
        let legacyReply = [key: try JSONSerialization.data(withJSONObject: legacyReceipt)]
        XCTAssertEqual(ready.receipt(in: legacyReply), .ready(id))
        XCTAssertFalse(ready.confirmsWatchAdjustmentSupport(in: legacyReply))

        let snapshot = WatchCollectionAdjustment(adjustments: [
            .init(effectiveFrom: start, slope: 1, offsetInMgDl: -12, curveCenterInMgDl: 100)
        ])
        let settings = Request.Settings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil),
            nightscout: .init(version: 1, revision: 1, enabled: false, destination: nil, schedule: nil, enabledSince: start),
            credentials: nil, watchCollectionAdjustment: snapshot)
        let start = try Request(action: .start, id: id, profile: Data([1]), settings: settings)
        XCTAssertEqual(Request(payload: start.payload)?.settings?.watchCollectionAdjustment, snapshot)
        XCTAssertEqual(Request(payload: start.payload)?.profile, Data([1]))
        XCTAssertNil(Request(payload: start.payload.filter { $0.key != "directWatchGrantSettings" }))
        XCTAssertThrowsError(try Request(action: .settings, id: id, settings: settings))
    }

    func testCurrentCoreDataModelInfersMigrationFromV38OwnershipDefaults() throws {
        let bundle = Bundle.main
        let momd = try XCTUnwrap(bundle.url(forResource: "xdrip", withExtension: "momd"))
        let oldModelURL = momd.appendingPathComponent("xdrip v38.mom")
        let oldModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: oldModelURL))
        let currentModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: momd))
        let previousModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: momd.appendingPathComponent("xdrip v42.mom")))
        XCTAssertNotNil(try NSMappingModel.inferredMappingModel(forSourceModel: previousModel, destinationModel: currentModel))
        let mapping = try NSMappingModel.inferredMappingModel(forSourceModel: oldModel, destinationModel: currentModel)
        XCTAssertNotNil(mapping, "Expected Core Data to infer the Watch Dexcom Share ownership migration")
        let entity = try XCTUnwrap(currentModel.entitiesByName["BgReading"])
        XCTAssertEqual(entity.attributesByName["usesWatchCollectedAdjustment"]?.isOptional, true)
        XCTAssertEqual(entity.attributesByName["watchAdjustedValue"]?.isOptional, true)
        for key in ["watchNightscoutOwned", "watchDexcomShareOwned"] {
            let ownership = try XCTUnwrap(entity.attributesByName[key])
            XCTAssertEqual(ownership.attributeType, .booleanAttributeType)
            XCTAssertEqual(ownership.defaultValue as? Bool, false)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("migration.sqlite")
        let oldStore = NSPersistentStoreCoordinator(managedObjectModel: oldModel)
        let store = try oldStore.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url, options: nil)
        let oldContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        oldContext.persistentStoreCoordinator = oldStore
        try oldContext.performAndWait {
            let reading = NSEntityDescription.insertNewObject(forEntityName: "BgReading", into: oldContext)
            reading.setValue("existing-reading", forKey: "id")
            reading.setValue(start, forKey: "timeStamp")
            reading.setValue(false, forKey: "calibrationFlag")
            reading.setValue(false, forKey: "hideSlope")
            try oldContext.save()
            oldContext.reset()
        }
        try oldStore.remove(store)

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: currentModel)
        _ = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url,
            options: [NSMigratePersistentStoresAutomaticallyOption: true, NSInferMappingModelAutomaticallyOption: true])
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let request = NSFetchRequest<BgReading>(entityName: "BgReading")
            let reading = try XCTUnwrap(context.fetch(request).first)
            XCTAssertEqual(reading.id, "existing-reading")
            XCTAssertFalse(reading.watchNightscoutOwned)
            XCTAssertFalse(reading.watchDexcomShareOwned)
        }
    }

    @MainActor func testWatchOutboxRestoresCommittedReadingAndVerifiesBeforeRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = "https://\(UUID().uuidString.lowercased()).example"
        defer { deleteWatchUploadTestCredentials(destination: destination) }
        let reading = adjustedLibreUploadReading()
        var methods: [String] = []
        var acceptedEntry: Data?
        var canReadBack = false
        let send: @MainActor (URLRequest) async throws -> (Data, URLResponse) = { request in
            let url = try XCTUnwrap(request.url)
            let method = try XCTUnwrap(request.httpMethod)
            methods.append(method)
            if method == "POST" {
                let body = try XCTUnwrap(request.httpBody)
                acceptedEntry = body
                let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
                XCTAssertNil(entries.first?["filtered"])
                XCTAssertNil(entries.first?["noise"])
                XCTAssertEqual(entries.first?["sgv"] as? Int, 65)
                throw URLError(.networkConnectionLost)
            }
            guard canReadBack else { throw URLError(.notConnectedToInternet) }
            return (try XCTUnwrap(acceptedEntry), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let original = DirectWatchNightscoutUploader(directory: directory, send: send)
        original.receiveConfiguration(try watchUploadTestConfiguration(destination: destination, revision: 1, enabled: true))
        XCTAssertTrue(original.shouldOwnNewReading(collectedAt: start, phoneReachable: true, phoneSyncDisabled: true))
        XCTAssertFalse(original.shouldOwnNewReading(collectedAt: start, phoneReachable: true, phoneSyncDisabled: false))
        XCTAssertTrue(original.stageReading(reading) { nil })

        let restored = DirectWatchNightscoutUploader(directory: directory, send: send)
        XCTAssertEqual(restored.pendingCount, 0)
        restored.reconcileStagedReadings(committedIDs: [reading.id])
        XCTAssertEqual(restored.pendingCount, 1)
        restored.retryPendingUploads()
        try await waitForWatchUpload(restored)
        XCTAssertEqual(methods, ["POST", "GET"])
        XCTAssertEqual(restored.readingStatus(forId: reading.id), .error)

        restored.receiveConfiguration(try watchUploadTestConfiguration(destination: destination, revision: 2, enabled: false))
        restored.retryPendingUploads()
        XCTAssertFalse(restored.isUploading)
        XCTAssertEqual(restored.pendingCount, 1)

        canReadBack = true
        restored.receiveConfiguration(try watchUploadTestConfiguration(destination: destination, revision: 3, enabled: true))
        try await waitForWatchUpload(restored)
        XCTAssertEqual(methods, ["POST", "GET", "GET"])
        XCTAssertEqual(restored.readingStatus(forId: reading.id), .uploaded)
    }

    @MainActor func testWatchUploadAuthenticationFailureKeepsOriginalDestinationAndUnblocksOnCredentialChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = "https://\(UUID().uuidString.lowercased()).example"
        let second = "https://\(UUID().uuidString.lowercased()).example"
        defer {
            deleteWatchUploadTestCredentials(destination: first)
            deleteWatchUploadTestCredentials(destination: second)
        }
        var requests: [URLRequest] = []
        let uploader = DirectWatchNightscoutUploader(directory: directory) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let fixed = url.query?.contains("token=fixed") == true
            let code = fixed ? 200 : 401
            let body = request.httpBody ?? Data("[]".utf8)
            return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)))
        }
        let reading = watchUploadReading(at: start)
        uploader.receiveConfiguration(try watchUploadTestConfiguration(destination: first, revision: 1, enabled: true))
        XCTAssertTrue(uploader.stageReading(id: reading.id, timeStamp: reading.timeStamp, mgDl: reading.mgDl) { nil })
        uploader.reconcileStagedReadings(committedIDs: [reading.id])
        uploader.retryPendingUploads()
        try await waitForWatchUpload(uploader)
        XCTAssertEqual(uploader.readingStatus(forId: reading.id), .error)

        uploader.receiveConfiguration(try watchUploadTestConfiguration(destination: second, revision: 2, enabled: true))
        XCTAssertFalse(uploader.isUploading)
        XCTAssertEqual(uploader.pendingCount, 1)
        uploader.receiveConfiguration(try watchUploadTestConfiguration(destination: first, revision: 3, enabled: true, token: "fixed"))
        try await waitForWatchUpload(uploader)
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "POST"])
        XCTAssertEqual(Set(requests.compactMap { $0.url?.host }), [try XCTUnwrap(URL(string: first)?.host)])
        XCTAssertEqual(uploader.readingStatus(forId: reading.id), .uploaded)
    }

    /// Readings of a manual handoff keep their address. An old one that is down must not hold up the current one.
    @MainActor func testAnEarlierNightscoutAddressThatIsDownDoesNotHoldUpTheCurrentOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = "https://\(UUID().uuidString.lowercased()).example"
        let second = "https://\(UUID().uuidString.lowercased()).example"
        defer {
            deleteWatchUploadTestCredentials(destination: first)
            deleteWatchUploadTestCredentials(destination: second)
        }
        let uploader = DirectWatchNightscoutUploader(directory: directory) { request in
            let url = try XCTUnwrap(request.url)
            guard second.hasSuffix(try XCTUnwrap(url.host)) else { throw URLError(.cannotConnectToHost) }
            return (request.httpBody ?? Data("[]".utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        func collect(_ minutes: [Double]) async throws -> [DirectWatchServiceReadingStatus] {
            let ids = minutes.map { "reading-\($0)" }
            for (id, minute) in zip(ids, minutes) {
                XCTAssertTrue(uploader.stageReading(id: id, timeStamp: start.addingTimeInterval(minute * 60), mgDl: 100) { nil })
            }
            uploader.reconcileStagedReadings(committedIDs: Set(ids))
            uploader.retryPendingUploads()
            try await waitForWatchUpload(uploader)
            return ids.map(uploader.readingStatus)
        }
        uploader.receiveConfiguration(try watchUploadTestConfiguration(destination: first, revision: 1, enabled: true))
        let earlier = try await collect((0..<10).map { Double($0) })
        XCTAssertEqual(earlier.filter { $0 == .pending }.count, 9, "only one was tried")
        uploader.receiveConfiguration(try watchUploadTestConfiguration(destination: second, revision: 2, enabled: true))
        try await waitForWatchUpload(uploader)
        for minutes in [[30.0], [35], [40, 45, 50, 55]] {
            let statuses = try await collect(minutes)
            XCTAssertEqual(statuses, minutes.map { _ in .uploaded })
        }
        XCTAssertEqual(uploader.pendingCount, 10)
    }

    private func watchUploadTestConfiguration(destination: String, revision: Double, enabled: Bool, token: String = "test") throws -> [String: Any] {
        let configuration = DirectWatchNightscoutConfiguration(version: 1, revision: revision, enabled: enabled,
            destination: destination, schedule: nil, enabledSince: start)
        return [
            DirectWatchUploadSettings.nightscoutConfigurationKey: try JSONEncoder().encode(configuration),
            DirectWatchUploadSettings.nightscoutCredentialsKey: try JSONEncoder().encode(DirectWatchNightscoutCredentials(secretHash: nil, token: token))
        ]
    }

    private func deleteWatchUploadTestCredentials(destination: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.nightscout",
                       kSecAttrAccount: destination] as CFDictionary)
    }

    @MainActor private func waitForWatchUpload(_ uploader: DirectWatchNightscoutUploader) async throws {
        for _ in 0..<100 where uploader.isUploading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(uploader.isUploading)
    }

    func testWatchAlarmSchedulesRoundTripWithoutBreakingLegacyConfiguration() throws {
        var configuration = configuration()
        configuration.urgentLowSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 55)]
        configuration.lowSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: 70),
                                     DirectWatchAlertEntry(startMinute: 480, threshold: 75)]
        let data = try JSONEncoder().encode(configuration)
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchConfiguration.self, from: data), configuration)
        XCTAssertTrue(configuration.isValid())
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "urgentLowSchedule")
        legacy.removeValue(forKey: "lowSchedule")
        let old = try JSONDecoder().decode(DirectWatchConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(old.isValid())
        XCTAssertNil(old.urgentLowSchedule)
        XCTAssertNil(old.lowSchedule)
        configuration.lowSchedule = [DirectWatchAlertEntry(startMinute: 0, threshold: .nan)]
        XCTAssertTrue(configuration.isValid())
        XCTAssertNil(DirectWatchAlertEntry.current(in: configuration.lowSchedule, at: .now))
    }

    func testWatchAlertsIgnoreDisabledFlagsInPreviouslySyncedPhoneSchedules() throws {
        // Older snapshots included phone flags. Decoding must discard them, so a Watch
        // switch can enable an alert even when that time period is disabled on the phone.
        let data = Data(#"[{"startMinute":0,"threshold":60,"enabled":false}]"#.utf8)
        let schedule = try JSONDecoder().decode([DirectWatchAlertEntry].self, from: data)
        let now = Date()
        let entry = DirectWatchAlertEntry.current(in: schedule, at: now)
        XCTAssertEqual(DirectWatchAlertPolicy.glucoseAlert(value: 55, measuredAt: now, now: now,
            urgent: nil, low: entry, urgentEnabled: false, lowEnabled: true,
            lastUrgent: nil, lastLow: nil), .low)
        XCTAssertEqual(DirectWatchAlertPolicy.glucoseAlert(value: 55, measuredAt: now, now: now,
            urgent: entry, low: nil, urgentEnabled: true, lowEnabled: false,
            lastUrgent: nil, lastLow: nil), .urgentLow)
        XCTAssertNil(DirectWatchAlertPolicy.glucoseAlert(value: 55, measuredAt: now, now: now,
            urgent: entry, low: entry, urgentEnabled: false, lowEnabled: false,
            lastUrgent: nil, lastLow: nil))
    }

    func testWatchAlertsRequireOverSixtySecondsWithoutLivePhoneContact() {
        let now = Date(timeIntervalSince1970: 10000)
        XCTAssertFalse(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: now.addingTimeInterval(-61), now: now))
        XCTAssertTrue(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: nil, now: now))
        XCTAssertFalse(DirectWatchAlertPolicy.mayNotify(collecting: false, lastPhoneContact: nil, now: now))
        XCTAssertFalse(DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: now.addingTimeInterval(60), now: now))
    }

    func testWatchAlarmSchedulesFollowLocalTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 7200)!
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 10, day: 16))!
        let night = DirectWatchAlertEntry(startMinute: 0, threshold: 75)
        let day = DirectWatchAlertEntry(startMinute: 8 * 60, threshold: 65)
        let schedule = [day, night]
        XCTAssertEqual(DirectWatchAlertEntry.current(in: schedule, at: midnight, calendar: calendar), night)
        XCTAssertEqual(DirectWatchAlertEntry.current(in: schedule, at: midnight.addingTimeInterval(8 * 3600), calendar: calendar), day)
        XCTAssertEqual(DirectWatchAlertEntry.current(in: schedule, at: midnight.addingTimeInterval(24 * 3600), calendar: calendar), night)
        XCTAssertNil(DirectWatchAlertEntry.current(in: nil, at: midnight))
        XCTAssertNil(DirectWatchAlertEntry.current(in: [DirectWatchAlertEntry(startMinute: 1500, threshold: 70)], at: midnight))
    }

    func testRecentWatchBackfillDoesNotTriggerALiveAlert() {
        let threshold = DirectWatchAlertEntry(startMinute: 0, threshold: 70)
        let alert = DirectWatchAlertPolicy.glucoseAlert(
            value: 55, measuredAt: start, now: start.addingTimeInterval(60), isBackfill: true,
            urgent: threshold, low: nil, urgentEnabled: true, lowEnabled: false, lastUrgent: nil, lastLow: nil
        )
        XCTAssertNil(alert)
    }

    func testUrgentLowEscalatesImmediatelyAfterLowWithoutDuplicateLowAlert() {
        let now = Date(timeIntervalSince1970: 10000)
        let urgent = DirectWatchAlertEntry(startMinute: 0, threshold: 55)
        let low = DirectWatchAlertEntry(startMinute: 0, threshold: 70)
        func alert(_ value: Double, urgentEnabled: Bool = true, lowEnabled: Bool = true,
                   lastUrgent: Date? = nil, lastLow: Date? = nil, measuredAt: Date? = nil) -> DirectWatchAlertPolicy.GlucoseAlert? {
            DirectWatchAlertPolicy.glucoseAlert(value: value, measuredAt: measuredAt ?? now, now: now,
                urgent: urgent, low: low, urgentEnabled: urgentEnabled, lowEnabled: lowEnabled,
                lastUrgent: lastUrgent, lastLow: lastLow)
        }
        XCTAssertEqual(alert(65), .low)
        XCTAssertEqual(alert(50, lastLow: now), .urgentLow)
        XCTAssertNil(alert(50, lastUrgent: now))
        XCTAssertNil(alert(65, lastUrgent: now))
        XCTAssertEqual(alert(50, urgentEnabled: false), .low)
        XCTAssertNil(alert(50, urgentEnabled: false, lowEnabled: false))
        XCTAssertNil(alert(200))
        XCTAssertNil(alert(50, measuredAt: now.addingTimeInterval(-8 * 60)))
        XCTAssertNil(alert(50, measuredAt: now.addingTimeInterval(120)))
        XCTAssertEqual(alert(50, lastUrgent: now.addingTimeInterval(-15 * 60)), .urgentLow)
        XCTAssertEqual(DirectWatchAlertPolicy.glucoseAlert(value: 50, measuredAt: now, now: now,
            urgent: DirectWatchAlertEntry(startMinute: 0, threshold: 55), low: nil,
            urgentEnabled: true, lowEnabled: false, lastUrgent: nil, lastLow: nil), .urgentLow)
    }

    func testMissedReadingDeadlineMovesBeyondRecentPhoneContact() {
        let reading = Date(timeIntervalSince1970: 10000)
        XCTAssertEqual(DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: reading, lastPhoneContact: nil), reading.addingTimeInterval(21 * 60))
        let contact = reading.addingTimeInterval(30 * 60)
        XCTAssertEqual(DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: reading, lastPhoneContact: contact), contact.addingTimeInterval(61))
        XCTAssertEqual(DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: reading, lastPhoneContact: reading), reading.addingTimeInterval(21 * 60))
    }

    func testAnOverdueMissedReadingAlertIsOnlyShownWhenTheUserJustTurnedItOn() {
        let now = Date(timeIntervalSince1970: 10000), overdue = now.addingTimeInterval(-600)
        func schedules(_ deadline: Date, turnedOnAt: Date?) -> Bool {
            DirectWatchAlertPolicy.schedulesMissedReading(deadline: deadline, turnedOnAt: turnedOnAt, now: now)
        }
        XCTAssertTrue(schedules(now.addingTimeInterval(60), turnedOnAt: nil))
        XCTAssertFalse(schedules(overdue, turnedOnAt: nil), "it was already shown")
        XCTAssertTrue(schedules(overdue, turnedOnAt: now))
        XCTAssertFalse(schedules(overdue, turnedOnAt: now.addingTimeInterval(-60)), "it was shown after turning it on")
        XCTAssertFalse(schedules(overdue, turnedOnAt: overdue.addingTimeInterval(-60)), "it was on before the alert was due")
    }

    func testBackgroundGlucoseSkipsRepeatedReadingsButKeepsCorrectionsAndStatus() {
        for interval in [60.0, 300.0] {
            var updates = WatchBackgroundUpdates()
            var status = WatchStatus(generatedAt: 1000)
            status.therapyMetrics = .external(nil, at: start)
            var readings = WatchBgReadings(generatedAt: 1000, bgReadingValues: [110, 108],
                                           bgReadingDatesAsDouble: [1000, 1000 - interval])
            XCTAssertEqual(updates.update(readings, status: status), .glucose)
            readings.generatedAt += 1
            status.generatedAt += 1
            status.therapyMetrics = .external(nil, at: start.addingTimeInterval(1))
            XCTAssertEqual(updates.update(readings, status: status), .unchanged)
            status.phoneBLECollectionPaused = true
            XCTAssertEqual(updates.update(readings, status: status), .statusOnly)
            readings.bgReadingValues[1] = 109
            XCTAssertEqual(updates.update(readings, status: status), .glucose)
            readings.bgReadingDatesAsDouble[0] += interval
            XCTAssertEqual(updates.update(readings, status: status), interval == 60 ? .unchanged : .glucose)
            if interval == 60 {
                status.phoneBLECollectionPaused = false
                XCTAssertEqual(updates.update(readings, status: status), .statusOnly)
                readings.bgReadingDatesAsDouble[0] += 240
                XCTAssertEqual(updates.update(readings, status: status), .glucose)
            }
        }
    }

    func testBackgroundGlucoseWindowKeepsNewestReadingAtFiveMinuteSpacing() {
        let dates = (0...300).map { 20_000.0 - Double($0 * 60) }
        let readings = WatchBgReadings(bgReadingValues: dates, bgReadingDatesAsDouble: dates)
        for (lookback, count) in [(0.0, 1), (1800.0, 7), (18_000.0, 61)] {
            let window = readings.backgroundWindow(lookback: lookback)
            XCTAssertEqual(window.bgReadingDatesAsDouble.count, count)
            XCTAssertEqual(window.bgReadingDatesAsDouble.first, dates.first)
            XCTAssertEqual(window.bgReadingDatesAsDouble.last, dates[0] - lookback)
            XCTAssertEqual(window.bgReadingValues, window.bgReadingDatesAsDouble)
        }
    }

    func testBackgroundGlucoseRetriesOnlyTheFailedCurrentSubmission() {
        var updates = WatchBackgroundUpdates()
        let status = WatchStatus()
        var readings = WatchBgReadings(generatedAt: 1000, bgReadingValues: [110], bgReadingDatesAsDouble: [1000])
        XCTAssertEqual(updates.update(readings, status: status), .glucose)
        readings.generatedAt = 1300
        readings.bgReadingDatesAsDouble = [1300]
        XCTAssertEqual(updates.update(readings, status: status), .glucose)
        updates.failed(generatedAt: 1000)
        XCTAssertEqual(updates.update(readings, status: status), .unchanged)
        updates.failed(generatedAt: 1300)
        XCTAssertEqual(updates.update(readings, status: status), .glucose)
    }

    @MainActor
    func testConfigurationDeliveryNeverBlocksMainAndCoalescesWaitingSnapshots() async {
        let started = expectation(description: "First transfer started")
        let latest = expectation(description: "Latest transfer delivered")
        let duplicate = expectation(description: "Unchanged live refresh delivered")
        let release = DispatchSemaphore(value: 0)
        var call = 0 // Accessed only by the sender's serial queue.
        let sender = DirectWatchConfigurationSender { payload, changed in
            XCTAssertFalse(Thread.isMainThread)
            call += 1
            if call == 1 {
                XCTAssertEqual(payload["revision"] as? Int, 0)
                XCTAssertTrue(changed)
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            } else {
                XCTAssertEqual(payload["revision"] as? Int, 1000)
                if call == 2 {
                    XCTAssertTrue(changed)
                    latest.fulfill()
                } else {
                    XCTAssertEqual(call, 3)
                    XCTAssertFalse(changed)
                    duplicate.fulfill()
                }
            }
            return true
        }
        sender.enqueue(["revision": 0])
        await fulfillment(of: [started], timeout: 5)
        // Simulate a stalled framework call while the main thread keeps receiving changes.
        // Only the newest snapshot should survive, rather than 1000 retained send blocks.
        for revision in 1...1000 { sender.enqueue(["revision": revision]) }
        release.signal()
        await fulfillment(of: [latest], timeout: 5)
        sender.enqueue(["revision": 1000])
        await fulfillment(of: [duplicate], timeout: 5)
    }

    func testConfigurationDeliveryRetriesAfterAnInactiveSession() async {
        let inactive = expectation(description: "Session inactive")
        let retried = expectation(description: "Background retry retained")
        var call = 0 // Accessed only by the sender's serial queue.
        let sender = DirectWatchConfigurationSender { _, changed in
            XCTAssertTrue(changed)
            call += 1
            if call == 1 {
                inactive.fulfill()
                return false
            }
            retried.fulfill()
            return true
        }
        sender.enqueue(["revision": 1])
        await fulfillment(of: [inactive], timeout: 5)
        sender.enqueue(["revision": 1])
        await fulfillment(of: [retried], timeout: 5)
    }

    func testLogRequestsPreservePreviousReceiptUntilANewExportArrives() throws {
        let suite = "DirectWatchLogs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DirectWatchSettings.recordLogsReceived(now: start, in: defaults)
        let requestedAt = start.addingTimeInterval(60)
        DirectWatchSettings.recordLogRequest(queued: true, now: requestedAt, in: defaults)
        // Navigating away or relaunching must retain both the earlier receipt and the wait.
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(reopened.object(forKey: DirectWatchSettings.logsReceivedDateKey) as? Date, start)
        XCTAssertEqual(reopened.object(forKey: DirectWatchSettings.logsRequestedDateKey) as? Date, requestedAt)
        DirectWatchSettings.recordLogRequest(queued: false, in: reopened)
        XCTAssertTrue(defaults.bool(forKey: DirectWatchSettings.logsFailedKey))
        XCTAssertNil(defaults.object(forKey: DirectWatchSettings.logsRequestedDateKey))
        XCTAssertEqual(defaults.object(forKey: DirectWatchSettings.logsReceivedDateKey) as? Date, start)
        // An export sent directly from the Watch also clears a failed or pending request.
        let receivedAt = start.addingTimeInterval(120)
        DirectWatchSettings.recordLogsReceived(now: receivedAt, in: defaults)
        XCTAssertFalse(defaults.bool(forKey: DirectWatchSettings.logsFailedKey))
        XCTAssertNil(defaults.object(forKey: DirectWatchSettings.logsRequestedDateKey))
        XCTAssertEqual(defaults.object(forKey: DirectWatchSettings.logsReceivedDateKey) as? Date, receivedAt)
    }

    func testTelemetryResetDoesNotRemoveConfigurationChoicesOrRevisionClock() throws {
        let suite = "DirectWatchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let telemetry = [DirectWatchSettings.lastConnectedDateKey, DirectWatchSettings.lastCollectedDateKey,
                         DirectWatchSettings.lastContactDateKey, DirectWatchSettings.lastStatusKey,
                         DirectWatchSettings.lastStatusDateKey, DirectWatchSettings.unavailableReasonKey]
        telemetry.forEach { defaults.set("previous binding", forKey: $0) }
        let configurationData = try JSONEncoder().encode(configuration())
        defaults.set(configurationData, forKey: DirectWatchSettings.configurationKey)
        defaults.set("8ABCDE", forKey: DirectWatchSettings.pausedKey)
        defaults.set(123, forKey: DirectWatchSettings.collectionControlClockKey)
        DirectWatchSettings.clearTelemetry(in: defaults)
        telemetry.forEach { XCTAssertNil(defaults.object(forKey: $0)) }
        XCTAssertEqual(defaults.data(forKey: DirectWatchSettings.configurationKey), configurationData)
        XCTAssertEqual(defaults.string(forKey: DirectWatchSettings.pausedKey), "8ABCDE")
        XCTAssertEqual(defaults.double(forKey: DirectWatchSettings.collectionControlClockKey), 123)
    }

    func testSessionHistoryDoesNotInventResumeGapAfterFirstReadingWasPruned() throws {
        var session = DirectWatchCollectionSession(id: UUID(), connection: configuration().connectionIdentity,
                                                  startedAt: start, isResume: true)
        var first = try XCTUnwrap(reading(seconds: 4900).asDirectWatchBgReading())
        first.collectionSessionId = session.id
        first.watchCollectedAt = start.addingTimeInterval(324)
        session.firstReadingID = first.id
        var later = try XCTUnwrap(reading(seconds: 5200).asDirectWatchBgReading())
        later.collectionSessionId = session.id
        later.watchCollectedAt = start.addingTimeInterval(650)
        XCTAssertEqual(session.intervalBefore(first, in: [first, later]), 324)
        XCTAssertEqual(session.intervalBefore(later, in: [first, later]), 326)
        XCTAssertNil(session.intervalBefore(later, in: [later]))
        let restored = try JSONDecoder().decode(DirectWatchCollectionSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored.firstReadingID, first.id)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        legacy.removeValue(forKey: "firstReadingID")
        let legacySession = try JSONDecoder().decode(DirectWatchCollectionSession.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(legacySession.firstReadingID)
    }

    func testCollectionIntervalsUseResumeAndPreviousAcquisitionWithinTheSameSession() throws {
        let session = DirectWatchCollectionSession(id: UUID(), connection: configuration().connectionIdentity,
                                                  startedAt: start, isResume: true)
        var first = try XCTUnwrap(reading(seconds: 4900).asDirectWatchBgReading())
        first.collectionSessionId = session.id
        first.watchCollectedAt = start.addingTimeInterval(324)
        var next = try XCTUnwrap(reading(seconds: 5200).asDirectWatchBgReading())
        next.collectionSessionId = session.id
        next.watchCollectedAt = start.addingTimeInterval(650)
        // Another session cannot become this session's previous reading.
        var other = try XCTUnwrap(reading(seconds: 5000).asDirectWatchBgReading())
        other.collectionSessionId = UUID()
        other.watchCollectedAt = start.addingTimeInterval(640)
        XCTAssertEqual(session.intervalBefore(first, in: [first, next, other]), 324)
        XCTAssertEqual(session.intervalBefore(next, in: [first, next, other]), 326)
        XCTAssertNil(session.intervalBefore(other, in: [first, next, other]))
        next.collectionSessionId = nil
        XCTAssertNil(session.intervalBefore(next, in: [first, next, other]))
    }

    func testCollectedDexcomReadingsShowTheGapForDelayedLiveResponses() throws {
        let session = DirectWatchCollectionSession(id: UUID(), connection: configuration().connectionIdentity,
                                                   startedAt: start, isResume: true)
        var first = try XCTUnwrap(reading(seconds: 4900).asDirectWatchBgReading())
        first.collectionSessionId = session.id
        first.watchCollectedAt = start.addingTimeInterval(3600)
        var latest = try XCTUnwrap(reading(seconds: 5500).asDirectWatchBgReading())
        latest.collectionSessionId = session.id
        latest.watchCollectedAt = start.addingTimeInterval(4205)
        var history = try XCTUnwrap(reading(seconds: 5200).asDirectWatchBgReading())
        history.collectionSessionId = session.id
        history.watchCollectedAt = start.addingTimeInterval(4200)
        history.watchBackfilled = true

        XCTAssertTrue(latest.isWatchBackfill)
        XCTAssertFalse(latest.isBackfilledInCollectedReadings)
        XCTAssertTrue(history.isBackfilledInCollectedReadings)
        XCTAssertEqual(session.intervalBefore(latest, in: [latest, history, first]), 605)
    }

    func testLibreCollectionIntervalIgnoresHistoryAcquiredBetweenLiveReadings() {
        let session = DirectWatchCollectionSession(id: UUID(), connection: nil, startedAt: start, isResume: false)
        func sample(_ minute: Int, collectedAt: TimeInterval, backfilled: Bool = false) -> DirectWatchBgReading {
            DirectWatchBgReading(id: "libre:\(minute)", physicalSensorSessionId: "libre",
                                 timeStamp: start.addingTimeInterval(Double(minute) * 60), mgDl: 100, overlapWindow: 30,
                                 watchCollectedAt: start.addingTimeInterval(collectedAt), watchBackfilled: backfilled,
                                 collectionSessionId: session.id)
        }
        let readings = [sample(5, collectedAt: 310), sample(2, collectedAt: 180, backfilled: true), sample(1, collectedAt: 70)]
        XCTAssertEqual(session.intervalBefore(readings[0], in: readings), 240)
    }

    func testG6WatchBackfillDecodesSplitFramesAndKeepsHistoryProvenance() throws {
        let live = reading(seconds: 4600)
        let previous = live.measuredAt.addingTimeInterval(-900)
        let history = try XCTUnwrap(DexcomWatchBackfill(liveReading: live, collectionStartedAt: previous, storedReadingTimes: [previous]))
        let stream = DexcomBackfillStream()
        var records = Data(repeating: 0, count: 4)
        for seconds in [UInt32(4000), 4300, 4600] {
            records.append(seconds)
            records.append(UInt16(100))
            records.append(contentsOf: [6, 0])
        }
        stream.push(Data([1, 0]) + records.prefix(11))
        stream.push(Data([2, 0]) + records.dropFirst(11))

        let recovered = history.readings(fromG6: stream)
        XCTAssertEqual(recovered.map(\.timeStamp), [previous.addingTimeInterval(300), previous.addingTimeInterval(600)])
        XCTAssertTrue(recovered.allSatisfy(\.isBackfilledInCollectedReadings))
        let encoded = try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(recovered))
        XCTAssertEqual(try JSONDecoder().decode([DirectWatchBgReading].self, from: encoded), recovered)
    }

    func testG6BackfillStreamCanResumeDecodingAfterAnIncompleteRecord() {
        let stream = DexcomBackfillStream()
        var records = Data(repeating: 0, count: 4)
        for (seconds, state) in [(UInt32(300), UInt8(6)), (600, 0x12), (900, 6)] {
            records.append(seconds)
            records.append(UInt16(100))
            records.append(contentsOf: [state, 0])
        }

        stream.push(Data([1, 0]) + records.prefix(9))
        XCTAssertTrue(stream.decode().isEmpty)
        stream.push(Data([2, 0]) + records[9..<17])
        XCTAssertEqual(stream.decode().map(\.dexTime), [300])
        XCTAssertTrue(stream.decode().isEmpty)
        let thirdFrame = Data([0, 0, 3, 0]) + records.dropFirst(17)
        stream.push(thirdFrame.dropFirst(2))
        XCTAssertEqual(stream.decode().map(\.dexTime), [900])
        XCTAssertTrue(stream.decode().isEmpty)
    }

    func testG7WatchBackfillUsesLiveSensorClockAndRejectsOutOfWindowSamples() throws {
        let live = DirectWatchReading(transmitterID: "DXCM1234", sensorStartCounter: 1, sensorStartDate: start,
            transmitterSeconds: 1800, measuredAt: start.addingTimeInterval(1800), mgDl: 105, state: 6, family: .g7)
        let previous = start.addingTimeInterval(1200)
        let history = try XCTUnwrap(DexcomWatchBackfill(liveReading: live, collectionStartedAt: previous, storedReadingTimes: [previous]))
        XCTAssertEqual(history.g7Request(), Data([0x59, 0xB0, 0x04, 0, 0, 0x08, 0x07, 0, 0]))
        var packet = Data()
        packet.append(UInt32(1500))
        packet.append(contentsOf: [100, 0, 6, 0, 0])

        let recovered = try XCTUnwrap(history.reading(fromG7: packet))
        XCTAssertEqual(recovered.timeStamp, start.addingTimeInterval(1500))
        XCTAssertEqual(recovered.physicalSensorSessionId, live.asDirectWatchBgReading()?.physicalSensorSessionId)
        XCTAssertTrue(recovered.isBackfilledInCollectedReadings)
        XCTAssertNil(history.reading(seconds: 1100, glucose: 100, state: 6))
        XCTAssertNil(history.reading(seconds: 1800, glucose: 100, state: 6))
        packet[6] = 0x12
        XCTAssertNil(history.reading(fromG7: packet))
        XCTAssertNil(DexcomWatchBackfill(liveReading: live, collectionStartedAt: previous,
                                       storedReadingTimes: [recovered.timeStamp, previous]))
    }

    func testWatchHistoryStartsAtTheCurrentCollectionSessionAndRetriesAnUnfilledGap() throws {
        let live = reading(seconds: 4600)
        let sessionStart = live.measuredAt.addingTimeInterval(-550)
        let previousRun = live.measuredAt.addingTimeInterval(-28_800)
        let first = try XCTUnwrap(DexcomWatchBackfill(liveReading: live, collectionStartedAt: sessionStart,
                                                    storedReadingTimes: [previousRun]))
        XCTAssertEqual(first.window, sessionStart...live.measuredAt)
        XCTAssertNil(first.reading(seconds: 4000, glucose: 100, state: 6))
        let recovered = try XCTUnwrap(first.reading(seconds: 4300, glucose: 100, state: 6))
        var oldHistory = recovered
        let lateStart = recovered.timeStamp.addingTimeInterval(1)
        oldHistory.collectionSessionId = UUID()
        let session = DirectWatchCollectionSession(id: try XCTUnwrap(oldHistory.collectionSessionId),
                                                   connection: nil, startedAt: lateStart, isResume: false)
        XCTAssertTrue(DirectWatchCollectionSession.readingsWithinSessions([oldHistory], sessions: [session]).isEmpty)

        let next = DirectWatchReading(transmitterID: live.transmitterID, sensorStartCounter: live.sensorStartCounter,
            sensorStartDate: live.sensorStartDate, transmitterSeconds: 5200,
            measuredAt: live.measuredAt.addingTimeInterval(600), mgDl: 105, state: 6)
        let newestGap = try XCTUnwrap(DexcomWatchBackfill(liveReading: next, collectionStartedAt: sessionStart,
                                                        storedReadingTimes: [live.measuredAt, previousRun]))
        let missing = try XCTUnwrap(newestGap.reading(seconds: 4900, glucose: 100, state: 6))
        XCTAssertEqual(missing.timeStamp, live.measuredAt.addingTimeInterval(300))
        let retry = try XCTUnwrap(DexcomWatchBackfill(liveReading: next, collectionStartedAt: sessionStart,
                                                    storedReadingTimes: [missing.timeStamp, live.measuredAt, previousRun]))
        XCTAssertEqual(retry.window.upperBound, live.measuredAt)
        let olderGap = try XCTUnwrap(DexcomWatchBackfill(liveReading: next, collectionStartedAt: sessionStart,
            storedReadingTimes: [live.measuredAt, previousRun], deferredWindows: [newestGap.window]))
        XCTAssertEqual(olderGap.window, first.window)
        XCTAssertNil(DexcomWatchBackfill(liveReading: next, collectionStartedAt: sessionStart,
            storedReadingTimes: [live.measuredAt, previousRun], deferredWindows: [newestGap.window, first.window]))
    }

    func testSecondaryWatchConfirmationPersistsWithoutChangingReadingProvenance() throws {
        let modelDirectory = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v36.mom")))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let phoneReading = BgReading(timeStamp: start, sensor: nil, calibration: nil, rawData: 100,
                                         deviceName: "Anubis G6", nsManagedObjectContext: context)
            phoneReading.calculatedValue = 100
            let confirmation = start.addingTimeInterval(600)
            phoneReading.recordWatchCollection(at: confirmation)
            phoneReading.recordWatchCollection(at: confirmation.addingTimeInterval(60))
            try context.save()
            let objectID = phoneReading.objectID
            context.reset()
            let restored = try XCTUnwrap(context.existingObject(with: objectID) as? BgReading)
            XCTAssertFalse(restored.valueIsFromWatch)
            XCTAssertEqual(restored.watchReceivedAt, confirmation)
            XCTAssertEqual(restored.timeStamp, start)
            XCTAssertEqual(restored.calculatedValue, 100)
            XCTAssertEqual(restored.deviceName, "Anubis G6")
            // A retransmission also preserves the original Watch provenance and receipt time.
            restored.valueIsFromWatch = true
            restored.recordWatchCollection(at: confirmation.addingTimeInterval(120))
            XCTAssertTrue(restored.valueIsFromWatch)
            XCTAssertEqual(restored.watchReceivedAt, confirmation)
        }
    }

    func testSingleLinkOverlapPreservesOneLiveCollector() throws {
        let modelDirectory = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v36.mom")))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator

        context.performAndWait {
            let reading = BgReading(timeStamp: start, sensor: nil, calibration: nil, rawData: 100,
                                    deviceName: "Libre 3", nsManagedObjectContext: context)
            let receivedAt = start.addingTimeInterval(60)
            reading.phoneCollectedLive = true
            reading.recordWatchCollection(at: receivedAt, allowsSharedCollection: false)
            XCTAssertFalse(reading.valueIsFromWatch)
            XCTAssertFalse(reading.wasAlsoCollectedByWatch)

            reading.phoneCollectedLive = false
            reading.backfilledAt = receivedAt
            reading.recordWatchCollection(at: receivedAt, allowsSharedCollection: false)
            XCTAssertTrue(reading.valueIsFromWatch)
            XCTAssertFalse(reading.wasAlsoCollectedByWatch)
            XCTAssertNil(reading.backfilledAt)
        }
    }

    func testWatchFirstCollectionBecomesSharedRegardlessOfAcquisitionDelayAndPersists() throws {
        let modelDirectory = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v36.mom")))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            for delta in [0.0, 10, 15, 15.001, 20, 60, 600] {
                let value = BgReading(timeStamp: start, sensor: nil, calibration: nil, rawData: 100,
                                      deviceName: "Anubis G6", nsManagedObjectContext: context)
                value.calculatedValue = 100
                value.valueIsFromWatch = true
                let receipt = start.addingTimeInterval(3600)
                let acquiredAt = receipt.addingTimeInterval(-delta)
                value.watchCollectedAt = acquiredAt
                value.watchReceivedAt = receipt
                // This is the same matched reading, even when buffering or offline sync
                // separates the two collectors. Only one saved glucose value is retained.
                XCTAssertTrue(value.recordPhoneCollection())
                XCTAssertFalse(value.recordPhoneCollection())
                try context.save()
                let objectID = value.objectID
                context.reset()
                let restored = try XCTUnwrap(context.existingObject(with: objectID) as? BgReading)
                XCTAssertFalse(restored.valueIsFromWatch)
                XCTAssertEqual(restored.watchCollectedAt, acquiredAt)
                XCTAssertEqual(restored.watchReceivedAt, receipt)
                XCTAssertEqual(restored.calculatedValue, 100)
                XCTAssertEqual(restored.timeStamp, start)
            }
            // Legacy Watch readings still confirm participation through their receipt timestamp.
            let legacy = BgReading(timeStamp: start, sensor: nil, calibration: nil, rawData: 100,
                                   deviceName: "Anubis G6", nsManagedObjectContext: context)
            legacy.valueIsFromWatch = true
            legacy.watchReceivedAt = start
            XCTAssertTrue(legacy.recordPhoneCollection())
            XCTAssertFalse(legacy.valueIsFromWatch)
            XCTAssertEqual(legacy.watchReceivedAt, start)
            XCTAssertNil(legacy.watchCollectedAt)
            let phoneOnly = BgReading(timeStamp: start, sensor: nil, calibration: nil, rawData: 100,
                                      deviceName: "Anubis G6", nsManagedObjectContext: context)
            XCTAssertTrue(phoneOnly.recordPhoneCollection())
            XCTAssertFalse(phoneOnly.recordPhoneCollection())
            XCTAssertNil(phoneOnly.watchReceivedAt)
        }
    }

    func testLiveCollectionAttributionSurvivesBackfillInEitherArrivalOrder() throws {
        let modelDirectory = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v36.mom")))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            for phoneFirst in [false, true] {
                for phoneLive in [false, true] {
                    for watchLive in [false, true] {
                        let value = BgReading(timeStamp: start, sensor: nil, calibration: nil, rawData: 100,
                                              deviceName: "Anubis G6", nsManagedObjectContext: context)
                        value.calculatedValue = 100
                        // A live Watch reading can reach the phone an hour later. Only its
                        // acquisition path matters, never the order of sync and phone backfill.
                        let collectedAt = start.addingTimeInterval(watchLive ? 60 : 600)
                        let receivedAt = start.addingTimeInterval(3600)
                        if phoneFirst {
                            value.phoneCollectedLive = NSNumber(value: phoneLive)
                            value.watchCollectedLive = false
                            value.backfilledAt = phoneLive ? nil : start.addingTimeInterval(1800)
                            value.recordWatchCollection(at: receivedAt, collectedAt: collectedAt, isBackfill: !watchLive)
                        } else {
                            value.valueIsFromWatch = true
                            value.phoneCollectedLive = false
                            value.watchCollectedLive = NSNumber(value: watchLive)
                            value.watchReceivedAt = receivedAt
                            value.watchCollectedAt = collectedAt
                            value.backfilledAt = watchLive ? nil : collectedAt
                            value.recordPhoneCollection(isBackfill: !phoneLive)
                        }
                        try context.save()
                        let objectID = value.objectID
                        context.reset()
                        let restored = try XCTUnwrap(context.existingObject(with: objectID) as? BgReading)
                        XCTAssertEqual(restored.wasAlsoCollectedByWatch, phoneLive && watchLive)
                        XCTAssertEqual(restored.valueIsFromWatch, phoneFirst ? (!phoneLive && watchLive) : !phoneLive)
                        XCTAssertEqual(restored.phoneCollectedLive?.boolValue, phoneLive)
                        XCTAssertEqual(restored.watchCollectedLive?.boolValue, watchLive)
                        XCTAssertEqual(restored.watchReceivedAt, receivedAt)
                        XCTAssertEqual(restored.watchCollectedAt, collectedAt)
                        XCTAssertEqual(restored.calculatedValue, 100)
                        XCTAssertEqual(restored.timeStamp, start)
                        if phoneLive || watchLive { XCTAssertNil(restored.backfilledAt) }

                        // Repeated historical copies must never erase earlier live evidence.
                        XCTAssertFalse(restored.recordPhoneCollection(isBackfill: true))
                        restored.recordWatchCollection(at: receivedAt, collectedAt: collectedAt, isBackfill: true)
                        XCTAssertEqual(restored.wasAlsoCollectedByWatch, phoneLive && watchLive)
                        XCTAssertEqual(restored.phoneCollectedLive?.boolValue, phoneLive)
                        XCTAssertEqual(restored.watchCollectedLive?.boolValue, watchLive)
                    }
                }
            }
        }
    }

    func testSessionHistoryRecordsAppliedTransitionsWithoutSplittingReconnects() throws {
        let connection = configuration().connectionIdentity
        var sessions: [DirectWatchCollectionSession] = []
        DirectWatchCollectionSession.update(&sessions, collecting: true, connection: connection, paused: false, now: start)
        let originalID = sessions[0].id
        // Repeated controls, foreground activation and a process restart keep the same session.
        sessions = try JSONDecoder().decode([DirectWatchCollectionSession].self, from: JSONEncoder().encode(sessions))
        DirectWatchCollectionSession.update(&sessions, collecting: true, connection: connection, paused: false, now: start.addingTimeInterval(60))
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].id, originalID)
        let appliedPause = start.addingTimeInterval(120)
        DirectWatchCollectionSession.update(&sessions, collecting: false, connection: connection, paused: true, now: appliedPause)
        DirectWatchCollectionSession.update(&sessions, collecting: false, connection: connection, paused: true, now: start.addingTimeInterval(180))
        XCTAssertEqual(sessions[0].endedAt, appliedPause)
        DirectWatchCollectionSession.update(&sessions, collecting: true, connection: connection, paused: false, now: start.addingTimeInterval(240))
        XCTAssertEqual(sessions.count, 2)
        XCTAssertTrue(sessions[1].isResume)
        XCTAssertNotEqual(sessions[1].id, originalID)
        XCTAssertNil(sessions[1].endedAt)
    }

    func testSessionHistoryClosesChangedBindingWithoutCallingItAPause() {
        var sessions: [DirectWatchCollectionSession] = []
        let first = configuration(slot: 1).connectionIdentity
        let second = configuration(slot: 2).connectionIdentity
        DirectWatchCollectionSession.update(&sessions, collecting: true, connection: first, paused: false, now: start)
        DirectWatchCollectionSession.update(&sessions, collecting: true, connection: second, paused: false, now: start.addingTimeInterval(60))
        XCTAssertEqual(sessions.count, 2)
        XCTAssertFalse(sessions[0].endedByPause)
        XCTAssertEqual(sessions[0].endedAt, start.addingTimeInterval(60))
        XCTAssertFalse(sessions[1].isResume)
    }

    func testBackfilledReadingRetainsItsCollectionSessionThroughEncoding() throws {
        var value = try XCTUnwrap(reading().asDirectWatchBgReading())
        value.watchCollectedAt = value.timeStamp.addingTimeInterval(900)
        value.collectionSessionId = UUID()
        let restored = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(restored.collectionSessionId, value.collectionSessionId)
        XCTAssertEqual(restored.timeStamp, value.timeStamp)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        legacy.removeValue(forKey: "collectionSessionId")
        XCTAssertNil(try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONSerialization.data(withJSONObject: legacy)).collectionSessionId)
    }

    @MainActor func testDexcomShareOutboxPausesAndResumesWithoutLosingReading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let username = "test-\(UUID().uuidString)"
        let keychainAccount = SHA256.hash(data: Data("\(ConstantsDexcomShare.usBaseShareUrl)|\(username)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        defer {
            SecItemDelete([kSecClass: kSecClassGenericPassword,
                           kSecAttrService: "xdrip.directWatch.dexcomShare",
                           kSecAttrAccount: keychainAccount] as CFDictionary)
        }
        var requestURLs: [URL] = []
        var postAttempts = 0
        var uploadedPayload: [String: Any]?
        let uploader = DirectWatchDexcomShareUploader(directory: directory) { request in
            let url = try XCTUnwrap(request.url)
            requestURLs.append(url)
            if url.path.hasSuffix("AuthenticatePublisherAccount") {
                return (Data("\"\(UUID().uuidString)\"".utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            if url.path.hasSuffix("LoginPublisherAccountById") {
                return (Data("\"\(UUID().uuidString)\"".utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            postAttempts += 1
            uploadedPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            if postAttempts == 1 { throw URLError(.networkConnectionLost) }
            let body = Data(#"{"Code":"DuplicateEgvPosted"}"#.utf8)
            return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)))
        }
        let reading = adjustedLibreUploadReading()
        uploader.receiveConfiguration(try shareUploadTestConfiguration(username: username, revision: 1, enabled: true))
        XCTAssertTrue(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: true, phoneSyncDisabled: true))
        XCTAssertFalse(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: true, phoneSyncDisabled: false))
        XCTAssertTrue(uploader.stageReading(reading) { nil })
        uploader.reconcileStagedReadings(committedIDs: [reading.id])
        uploader.retryPendingUploads()
        try await waitForShareUpload(uploader)
        XCTAssertEqual(uploader.pendingCount, 1)

        uploader.receiveConfiguration(try shareUploadTestConfiguration(username: username, revision: 2, enabled: false))
        uploader.retryPendingUploads()
        XCTAssertEqual(requestURLs.count, 3)
        XCTAssertEqual(uploader.pendingCount, 1)

        uploader.receiveConfiguration(try shareUploadTestConfiguration(username: username, revision: 3, enabled: true))
        try await waitForShareUpload(uploader)
        XCTAssertEqual(postAttempts, 2)
        XCTAssertEqual(uploader.pendingCount, 0)
        XCTAssertEqual(uploader.readingStatus(forId: reading.id), .uploaded)
        XCTAssertTrue(requestURLs.allSatisfy { $0.host == URL(string: ConstantsDexcomShare.usBaseShareUrl)?.host })
        XCTAssertEqual(requestURLs.first?.path, "/ShareWebServices/Services/General/AuthenticatePublisherAccount")
        let entries = try XCTUnwrap(uploadedPayload?["Egvs"] as? [[String: Any]])
        XCTAssertEqual(entries.first?["Value"] as? Int, 65)
        XCTAssertEqual(entries.first?["ST"] as? String, "/Date(1790000000000)/")
        XCTAssertEqual(uploadedPayload?["SN"] as? String, "SM12345678")
        let restored = DirectWatchDexcomShareUploader(directory: directory)
        XCTAssertEqual(restored.readingStatus(forId: reading.id), .uploaded)
    }

    @MainActor func testShareAccountChangeDuringLoginKeepsQueuedDeliveriesOnTheirOriginalAccounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstAccount = "test-\(UUID().uuidString)"
        let secondAccount = "test-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: directory)
            for username in [firstAccount, secondAccount] {
                let account = SHA256.hash(data: Data("\(ConstantsDexcomShare.usBaseShareUrl)|\(username)".utf8))
                    .map { String(format: "%02x", $0) }.joined()
                SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.dexcomShare",
                               kSecAttrAccount: account] as CFDictionary)
            }
        }
        let firstReading = watchUploadReading(at: start)
        let secondDate = start.addingTimeInterval(300)
        let secondReading = watchUploadReading(at: secondDate, transmitterSeconds: 900, mgDl: 125)
        let firstSession = UUID().uuidString
        let secondSession = UUID().uuidString
        let nextConfiguration = try shareUploadTestConfiguration(username: secondAccount, revision: 2, enabled: true)
        weak var receivingUploader: DirectWatchDexcomShareUploader?
        var authenticationAccounts: [String] = []
        var postedSessions: [String] = []
        let uploader = DirectWatchDexcomShareUploader(directory: directory) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.path.hasSuffix("AuthenticatePublisherAccount") {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
                authenticationAccounts.append(try XCTUnwrap(body["accountName"]))
                if authenticationAccounts.count == 1 {
                    let receiver = try XCTUnwrap(receivingUploader)
                    receiver.receiveConfiguration(nextConfiguration)
                    XCTAssertTrue(receiver.stageReading(id: secondReading.id, timeStamp: secondReading.timeStamp,
                        mgDl: secondReading.mgDl, collectedAt: secondReading.watchCollectedAt) { (firstReading.timeStamp, firstReading.mgDl) })
                    receiver.reconcileStagedReadings(committedIDs: [secondReading.id])
                }
                return (try JSONEncoder().encode(UUID().uuidString), response)
            }
            if url.path.hasSuffix("LoginPublisherAccountById") {
                return (try JSONEncoder().encode(authenticationAccounts.last == firstAccount ? firstSession : secondSession), response)
            }
            let session = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "sessionId" }?.value
            postedSessions.append(try XCTUnwrap(session))
            return (Data(), response)
        }
        receivingUploader = uploader
        uploader.receiveConfiguration(try shareUploadTestConfiguration(username: firstAccount, revision: 1, enabled: true))
        XCTAssertTrue(uploader.stageReading(id: firstReading.id, timeStamp: firstReading.timeStamp,
            mgDl: firstReading.mgDl, collectedAt: firstReading.watchCollectedAt) { nil })
        uploader.reconcileStagedReadings(committedIDs: [firstReading.id])
        uploader.retryPendingUploads()
        try await waitForShareUpload(uploader)

        XCTAssertEqual(authenticationAccounts, [firstAccount, firstAccount, secondAccount])
        XCTAssertEqual(postedSessions, [firstSession, secondSession])
        XCTAssertEqual(uploader.pendingCount, 0)
    }

    @MainActor func testAnEarlierShareAccountThatFailsDoesNotHoldUpTheCurrentOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = "test-\(UUID().uuidString)"
        let second = "test-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: directory)
            for username in [first, second] {
                let account = SHA256.hash(data: Data("\(ConstantsDexcomShare.usBaseShareUrl)|\(username)".utf8))
                    .map { String(format: "%02x", $0) }.joined()
                SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.dexcomShare",
                               kSecAttrAccount: account] as CFDictionary)
            }
        }
        let uploader = DirectWatchDexcomShareUploader(directory: directory) { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            if body?["accountName"] as? String == first { throw URLError(.cannotConnectToHost) }
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (try JSONEncoder().encode(UUID().uuidString), response)
        }
        func collect(_ minutes: [Double]) async throws -> [DirectWatchServiceReadingStatus] {
            let ids = minutes.map { "reading-\($0)" }
            for (id, minute) in zip(ids, minutes) {
                let date = start.addingTimeInterval(minute * 60)
                XCTAssertTrue(uploader.stageReading(id: id, timeStamp: date, mgDl: 100, collectedAt: date) { nil })
            }
            uploader.reconcileStagedReadings(committedIDs: Set(ids))
            uploader.retryPendingUploads()
            try await waitForShareUpload(uploader)
            return ids.map(uploader.readingStatus)
        }
        uploader.receiveConfiguration(try shareUploadTestConfiguration(username: first, revision: 1, enabled: true))
        let earlier = try await collect((0..<10).map { Double($0 * 5) })
        XCTAssertEqual(earlier.filter { $0 == .pending }.count, 9, "only one was tried")
        uploader.receiveConfiguration(try shareUploadTestConfiguration(username: second, revision: 2, enabled: true))
        try await waitForShareUpload(uploader)
        for minutes in [[60.0], [65], [70, 75, 80, 85]] {
            let statuses = try await collect(minutes)
            XCTAssertEqual(statuses, minutes.map { _ in .uploaded })
        }
        XCTAssertEqual(uploader.pendingCount, 10)
    }

    private func shareUploadTestConfiguration(username: String, revision: Double, enabled: Bool) throws -> [String: Any] {
        let configuration = DirectWatchDexcomShareConfiguration(version: 1, revision: revision, enabled: enabled,
            baseURL: ConstantsDexcomShare.usBaseShareUrl, username: username, serialNumber: "SM12345678",
            schedule: nil, enabledSince: start)
        let credentials = DirectWatchDexcomShareCredentials(username: username, password: "test-password")
        return [DirectWatchUploadSettings.dexcomShareConfigurationKey: try JSONEncoder().encode(configuration),
                DirectWatchUploadSettings.dexcomShareCredentialsKey: try JSONEncoder().encode(credentials)]
    }

    @MainActor private func waitForShareUpload(_ uploader: DirectWatchDexcomShareUploader) async throws {
        for _ in 0..<100 where uploader.isUploading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(uploader.isUploading)
    }

    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private func configuration(slot: UInt8 = 1, anubis: Bool = false) -> DirectWatchConfiguration {
        DirectWatchConfiguration(transmitterID: "8ABCDE", slot: slot, isAnubis: anubis, sensorStartDate: start, isMgDl: true, low: 70, high: 180)
    }
    private func reading(state: UInt8 = 6, mgDl: Double = 100, startOffset: Double = 0, seconds: UInt32 = 4600) -> DirectWatchReading {
        DirectWatchReading(transmitterID: "8ABCDE", sensorStartCounter: 1000, sensorStartDate: start.addingTimeInterval(startOffset), transmitterSeconds: seconds, measuredAt: start.addingTimeInterval(3600), mgDl: mgDl, state: state)
    }

    private func watchUploadReading(at timeStamp: Date, transmitterSeconds: UInt32 = 600, mgDl: Double = 120) -> DirectWatchBgReading {
        DirectWatchBgReading(id: "8ABCDE:1:\(transmitterSeconds)", physicalSensorSessionId: "physical-session:g5g6:8ABCDE:1",
                             timeStamp: timeStamp, mgDl: mgDl, overlapWindow: ConstantsDirectWatch.nativeReadingDuplicateWindow,
                             watchCollectedAt: timeStamp)
    }

    func testCollectionControlRejectsOlderOfflineChoicesAndOrdersConcurrentChoices() throws {
        let connection = configuration().connectionIdentity
        let pause = DirectWatchCollectionControl(connection: connection, isPaused: true, now: start)
        let resume = DirectWatchCollectionControl(connection: connection, isPaused: false,
                                                  previousRevision: pause.revision, now: start.addingTimeInterval(-100))
        XCTAssertTrue(resume.isNewer(than: pause))
        XCTAssertFalse(pause.isNewer(than: resume))
        XCTAssertFalse(pause.isNewer(than: pause))
        XCTAssertEqual(DirectWatchCollectionControl.decode(pause.payload), pause)
        let concurrent = DirectWatchCollectionControl(connection: connection, isPaused: false, now: start)
        XCTAssertNotEqual(pause.isNewer(than: concurrent), concurrent.isNewer(than: pause))
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchCollectionControl.self,
                                               from: JSONEncoder().encode(pause)), pause)
        XCTAssertNil(DirectWatchCollectionControl.decode(["directWatchCollectionControl": Data(repeating: 0, count: 2049)]))
    }

    func testCollectionControlIsScopedToTransmitterFamilyAndSlot() {
        let control = DirectWatchCollectionControl(connection: configuration().connectionIdentity, isPaused: true, now: start)
        XCTAssertTrue(control.supersedes(nil, for: configuration().connectionIdentity))
        XCTAssertFalse(control.supersedes(nil, for: configuration(slot: 2).connectionIdentity))
        XCTAssertFalse(control.supersedes(nil, for: DirectWatchConnectionIdentity(transmitterID: "OTHER1", family: .g6, slot: 1)))
        XCTAssertFalse(control.supersedes(nil, for: DirectWatchConnectionIdentity(transmitterID: "8ABCDE", family: .g7, slot: 1)))
        XCTAssertFalse(control.supersedes(nil, for: nil))
        let oldTarget = DirectWatchCollectionControl(connection: configuration(slot: 2).connectionIdentity, isPaused: false,
                                                     now: start.addingTimeInterval(100))
        XCTAssertTrue(control.supersedes(oldTarget, for: configuration().connectionIdentity))
    }

    func testPausedBannerDoesNotReportOldReadingsAsAConnectionFailure() {
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false,
                                               latestReadingAt: start, now: start.addingTimeInterval(3600), isPaused: true), .paused)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: false, isSuspended: false,
                                               latestReadingAt: nil, now: start, isPaused: true), .off)
    }

    func testCounterStopsWhilePausedAndUsesTheLatestResumeOrConnection() {
        let oldConnection = start.addingTimeInterval(-3600)
        XCTAssertNil(DirectWatchCollectionPolicy.counterElapsed(resumedAt: start, lastConnectedAt: oldConnection,
                                                               isPaused: true, now: start))
        XCTAssertEqual(DirectWatchCollectionPolicy.counterElapsed(resumedAt: start, lastConnectedAt: oldConnection,
                                                                 isPaused: false, now: start), 0)
        let nextConnection = start.addingTimeInterval(60)
        XCTAssertEqual(DirectWatchCollectionPolicy.counterElapsed(resumedAt: start, lastConnectedAt: nextConnection,
                                                                 isPaused: false, now: start.addingTimeInterval(75)), 15)
        XCTAssertNil(DirectWatchCollectionPolicy.counterElapsed(resumedAt: nil, lastConnectedAt: nil,
                                                               isPaused: false, now: start))
        let control = DirectWatchCollectionControl(connection: configuration().connectionIdentity, isPaused: false,
                                                   previousRevision: start.timeIntervalSince1970 + 1000, now: start)
        XCTAssertEqual(control.resumedAt(for: configuration().connectionIdentity), start)
        XCTAssertNil(control.resumedAt(for: configuration(slot: 2).connectionIdentity))
    }

    func testConnectionTelemetryRejectsEarlierControlsOtherSlotsAndFutureTimes() throws {
        let config = configuration()
        let control = DirectWatchCollectionControl(connection: config.connectionIdentity, isPaused: false, now: start)
        let event = DirectWatchConnectionEvent(connection: config.connectionIdentity, connectedAt: start.addingTimeInterval(5), controlID: control.id)
        XCTAssertTrue(event.matches(config, control: control, now: start.addingTimeInterval(10)))
        XCTAssertFalse(event.matches(configuration(slot: 2), control: control, now: start.addingTimeInterval(10)))
        let newControl = DirectWatchCollectionControl(connection: config.connectionIdentity, isPaused: false,
                                                     previousRevision: control.revision, now: start.addingTimeInterval(10))
        XCTAssertFalse(event.matches(config, control: newControl, now: start.addingTimeInterval(10)))
        let future = DirectWatchConnectionEvent(connection: config.connectionIdentity, connectedAt: start.addingTimeInterval(1000), controlID: control.id)
        XCTAssertFalse(future.matches(config, control: control, now: start))
        XCTAssertEqual(DirectWatchConnectionEvent.decode(event.payload)?.connectedAt, event.connectedAt)
        var legacy = try XCTUnwrap(control.payload["directWatchCollectionControl"] as? Data)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        object.removeValue(forKey: "changedAt")
        legacy = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(DirectWatchCollectionControl.decode(["directWatchCollectionControl": legacy])?.changedAt)
    }

    func testResumeWaitsForANewConnectionWithoutReportingOldReadingsAsOverdue() {
        let oldReading = start.addingTimeInterval(-3600)
        let oldConnection = start.addingTimeInterval(-3500)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: oldReading,
                                               now: start, resumedAt: start, lastConnectedAt: oldConnection), .connecting)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: nil,
                                               now: start, resumedAt: start, lastConnectedAt: nil), .connecting)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: start.addingTimeInterval(-30),
                                               now: start, resumedAt: start, lastConnectedAt: oldConnection), .connecting)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: oldReading,
                                               now: start, isPaused: true, resumedAt: start, lastConnectedAt: oldConnection), .paused)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: start,
                                               now: start, resumedAt: start, lastConnectedAt: start), .current)
    }

    func testSingleLinkIndicatorUsesConnectionUntilFirstReadingAndThenUsesReadingAge() {
        let connecting = DirectWatchSingleLinkConnection(state: .scanning)
        let connected = DirectWatchSingleLinkConnection(state: .connected)
        XCTAssertEqual(DirectWatchReadingStatus(singleLinkConnection: connecting, latestReadingAt: nil, now: start), .connecting)
        XCTAssertEqual(DirectWatchReadingStatus(singleLinkConnection: connected, latestReadingAt: nil, now: start), .waiting)
        XCTAssertEqual(DirectWatchReadingStatus(singleLinkConnection: connecting, latestReadingAt: start, now: start), .current)

        let overdue = start.addingTimeInterval(ConstantsDirectWatch.readingOverdueAfter + 1)
        XCTAssertEqual(DirectWatchReadingStatus(singleLinkConnection: connected, latestReadingAt: start, now: overdue), .overdue)
    }

    func testSingleLinkReadingStatusIgnoresQueuedReadingsFromAnEarlierCollection() {
        let generation = UUID()
        var reading = watchUploadReading(at: start)
        XCTAssertFalse(reading.belongsToSingleLinkCollection(generation, physicalSensorSessionID: reading.physicalSensorSessionId))

        reading.collectionSessionId = UUID()
        XCTAssertFalse(reading.belongsToSingleLinkCollection(generation, physicalSensorSessionID: reading.physicalSensorSessionId))

        reading.collectionSessionId = generation
        XCTAssertFalse(reading.belongsToSingleLinkCollection(generation, physicalSensorSessionID: "different sensor"))
        XCTAssertTrue(reading.belongsToSingleLinkCollection(generation, physicalSensorSessionID: reading.physicalSensorSessionId))
    }

    func testLibreSyncPreservesTheCurrentHandoffForReadingStatus() throws {
        let generation = UUID()
        let earlier = DirectWatchBgReading(id: "sensor:5", physicalSensorSessionId: "sensor", timeStamp: start,
                                           mgDl: 120, overlapWindow: 30, collectionSessionId: UUID())
        let latest = DirectWatchBgReading(id: "sensor:6", physicalSensorSessionId: "sensor", timeStamp: start.addingTimeInterval(60),
                                          mgDl: 123, overlapWindow: 30, collectionSessionId: generation)
        let batch = [earlier, latest]
        for outgoing in [batch.suffix(1), batch.suffix(2)] {
            let payload = try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(outgoing))
            let received = try JSONDecoder().decode([DirectWatchBgReading].self, from: payload)
            XCTAssertEqual(received, Array(outgoing))
            let confirmed = received.filter { $0.belongsToSingleLinkCollection(generation, physicalSensorSessionID: "sensor") }
            XCTAssertEqual(confirmed, [latest])
        }
    }

    func testWaitingForFirstWatchReadingUsesTheSameOrangeAsConnecting() {
        let iphone = DirectWatchReadingStatus(singleLinkConnection: nil, latestReadingAt: nil, now: start)
        let watch = DirectWatchReadingStatus(singleLinkConnection: .init(state: .scanning), latestReadingAt: nil, now: start)
        let dexcom = DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: nil, now: start)

        XCTAssertEqual(ConstantsDirectWatch.statusColor(for: iphone), Color.orange)
        XCTAssertEqual(ConstantsDirectWatch.statusColor(for: watch), Color.orange)
        XCTAssertEqual(ConstantsDirectWatch.statusColor(for: dexcom), Color.orange)
        XCTAssertEqual(ConstantsDirectWatch.statusColor(for: .overdue), Color.red)
    }

    func testSharedBannerUsesReadingAgeAndSetupState() {
        func status(_ seconds: Double, configured: Bool = true, suspended: Bool = false) -> DirectWatchReadingStatus {
            DirectWatchReadingStatus(isConfigured: configured, isSuspended: suspended,
                                     latestReadingAt: start, now: start.addingTimeInterval(seconds))
        }
        XCTAssertEqual(status(ConstantsDirectWatch.readingDelayedAfter), .current)
        XCTAssertEqual(status(ConstantsDirectWatch.readingDelayedAfter + 1), .delayed)
        XCTAssertEqual(status(ConstantsDirectWatch.readingOverdueAfter), .delayed)
        XCTAssertEqual(status(ConstantsDirectWatch.readingOverdueAfter + 1), .overdue)
        XCTAssertEqual(status(0, configured: false), .off)
        XCTAssertEqual(status(0, suspended: true), .suspended)
        XCTAssertEqual(DirectWatchReadingStatus(isConfigured: true, isSuspended: false,
                                               latestReadingAt: nil, now: start), .waiting)
    }

    func testStandardG6AllowsEitherUnusedStandardSlot() {
        XCTAssertTrue(configuration().isValid(phoneSlot: 2))
        XCTAssertTrue(configuration(slot: 2).isValid(phoneSlot: 1))
        XCTAssertFalse(configuration(slot: 3).isValid(phoneSlot: 2))
        XCTAssertFalse(configuration(slot: 2).isValid(phoneSlot: 2))
        XCTAssertFalse(configuration(slot: 1).isValid(phoneSlot: 1))
    }

    func testPendingRecoveryRetriesKnownPeripheralBeforeForegroundDiscovery() {
        let policy = DirectWatchDexcomCollectionPolicy.self
        XCTAssertEqual(policy.pendingRecovery(startedAt: nil, now: start, isForeground: true, savedRetryCount: 0), .wait)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: start.addingTimeInterval(60), isForeground: true, savedRetryCount: 0), .wait)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: start.addingTimeInterval(2 * 60), isForeground: true, savedRetryCount: 0), .retrySavedPeripheral)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: start.addingTimeInterval(4 * 60), isForeground: true, savedRetryCount: 1), .retrySavedPeripheral)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: start.addingTimeInterval(6 * 60), isForeground: true, savedRetryCount: 2), .discoverInForeground)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: start.addingTimeInterval(8 * 3600), isForeground: false, savedRetryCount: 2), .retrySavedPeripheral)
    }

    func testBackgroundWakeRetriesStalledRequestsAndNeverStartsDiscovery() {
        let policy = DirectWatchDexcomCollectionPolicy.self
        let retryAt = start.addingTimeInterval(policy.pendingConnectionLimit)
        XCTAssertEqual(policy.pendingRecovery(startedAt: nil, now: retryAt, isForeground: false, savedRetryCount: 0), .wait)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: retryAt.addingTimeInterval(-1), isForeground: false, savedRetryCount: 0), .wait)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: retryAt, isForeground: false, savedRetryCount: 0), .retrySavedPeripheral)
        XCTAssertEqual(policy.pendingRecovery(startedAt: start, now: retryAt, isForeground: false, savedRetryCount: 100), .retrySavedPeripheral)
        // A new request gets a full grace period, even if another phone transfer wakes us immediately.
        XCTAssertEqual(policy.pendingRecovery(startedAt: retryAt, now: retryAt.addingTimeInterval(1), isForeground: false, savedRetryCount: 1), .wait)
        XCTAssertEqual(policy.pendingRecovery(startedAt: retryAt, now: start, isForeground: false, savedRetryCount: 1), .wait)
    }

    func testDisplayAndAlertConfigurationUpdatesKeepBluetoothConnection() {
        let original = configuration()
        var updated = original
        updated.isMgDl = false
        updated.low = 80
        updated.high = 200
        updated.deviceName = "Anubis G6"
        XCTAssertFalse(DirectWatchDexcomCollectionPolicy.requiresBluetoothRestart(previous: original, next: updated))
        XCTAssertTrue(DirectWatchDexcomCollectionPolicy.requiresBluetoothRestart(previous: original, next: nil))
        XCTAssertTrue(DirectWatchDexcomCollectionPolicy.requiresBluetoothRestart(previous: nil, next: original))
        updated.sensorStartDate = start.addingTimeInterval(3600)
        XCTAssertTrue(DirectWatchDexcomCollectionPolicy.requiresBluetoothRestart(previous: original, next: updated))
        XCTAssertTrue(DirectWatchDexcomCollectionPolicy.requiresBluetoothRestart(previous: original, next: configuration(slot: 2)))
    }

    func testG6ReconnectWaitsOutCompletedCycleWithoutMissingNextCycle() {
        let policy = DirectWatchDexcomCollectionPolicy.self
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: nil, failedAttempts: 0, now: start), 0)
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start, failedAttempts: 0, now: start), 60)
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start, failedAttempts: 0, now: start.addingTimeInterval(20)), 40)
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start, failedAttempts: 0, now: start.addingTimeInterval(60)), 0)
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start, failedAttempts: 0, now: start.addingTimeInterval(300)), 0)
        // Clock correction must not turn a one-minute pause into a long collection outage.
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start.addingTimeInterval(3600), failedAttempts: 0, now: start), 60)
        XCTAssertEqual(policy.reconnectDelay(family: .g7, completedAt: start, failedAttempts: 0, now: start), 0)
    }

    func testFailedConnectionsBackOffWithoutUnboundedDelay() {
        let policy = DirectWatchDexcomCollectionPolicy.self
        for (attempt, expected) in [(1, 2.0), (2, 4.0), (3, 8.0), (4, 16.0), (5, 30.0), (100, 30.0)] {
            XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: nil, failedAttempts: attempt, now: start), expected)
        }
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start, failedAttempts: 5, now: start), 60)
        XCTAssertEqual(policy.reconnectDelay(family: .g6, completedAt: start, failedAttempts: 5, now: start.addingTimeInterval(50)), 30)
    }

    func testInvalidDelayedRequestFallsBackOnlyOnceAndNeverLoops() {
        XCTAssertEqual(DirectWatchDexcomCollectionPolicy.invalidConnectionRecovery(usedDelayOption: true), .retryWithoutOptions)
        // The fallback sends no options. Rejection of that request must stop, rather than
        // generating the thousands of invalid-parameter retries seen on the physical Watch.
        for _ in 0..<10 {
            XCTAssertEqual(DirectWatchDexcomCollectionPolicy.invalidConnectionRecovery(usedDelayOption: false), .stopInvalidRequest)
        }
    }
    func testAnubisAllowsExtraSlotButRejectsPhoneConflict() {
        XCTAssertTrue(configuration(slot: 3, anubis: true).isValid(phoneSlot: 2))
        XCTAssertTrue(configuration(slot: 1, anubis: true).isValid(phoneSlot: 2))
        XCTAssertTrue(configuration(slot: 2, anubis: true).isValid(phoneSlot: 1))
        XCTAssertFalse(configuration(slot: 3, anubis: true).isValid(phoneSlot: 3))
    }
    func testAESChallengeMatchesIndependentOpenSSLVector() {
        XCTAssertEqual(DexcomG6WatchProtocol.challengeHash(transmitterID: "ABCDEF", challenge: Data(1...8)), Data([0x58, 0x71, 0x90, 0xca, 0x9b, 0xd5, 0x37, 0xe8]))
        XCTAssertNil(DexcomG6WatchProtocol.challengeHash(transmitterID: "BAD", challenge: Data(1...8)))
        XCTAssertNil(DexcomG6WatchProtocol.challengeHash(transmitterID: "ABCDEF", challenge: Data([1])))
    }
    func testCRCMatchesXModemCheckVector() {
        XCTAssertEqual(DexcomG6WatchProtocol.checksum(Data("123456789".utf8)), 0x31c3)
        XCTAssertEqual(DexcomG6WatchProtocol.command(0x30), Data([0x30, 0x53, 0x36]))
        XCTAssertTrue(DexcomG6WatchProtocol.hasValidCRC(DexcomG6WatchProtocol.command(0x24)))
    }
    func testGlucoseParserUsesTransmitterClockAndRejectsCorruption() {
        var bytes = Data([0x31, 0, 1, 0, 0, 0, 0xf8, 0x11, 0, 0, 123, 0, 6, 0])
        let crc = DexcomG6WatchProtocol.checksum(bytes)
        bytes.append(contentsOf: [UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)])
        let glucose = DexcomG6WatchProtocol.glucose(bytes)
        XCTAssertEqual(glucose?.seconds, 4600)
        XCTAssertEqual(glucose?.value, 123)
        XCTAssertEqual(glucose?.state, 6)
        bytes[10] = 124
        XCTAssertNil(DexcomG6WatchProtocol.glucose(bytes))
        XCTAssertNil(DexcomG6WatchProtocol.glucose(Data(bytes.prefix(12))))
    }
    func testOnlyUsableNativeStatesCanBeImported() {
        XCTAssertTrue(reading().isUsable)
        XCTAssertTrue(reading(state: 7).isUsable)
        for state: UInt8 in [0, 1, 2, 3, 4, 5, 15, 16, 18] { XCTAssertFalse(reading(state: state).isUsable) }
        XCTAssertFalse(reading(mgDl: .nan).isUsable)
        XCTAssertFalse(reading(mgDl: 0).isUsable)
    }
    func testDifferentSessionAndFutureReadingsAreRejected() {
        let now = start.addingTimeInterval(7200)
        XCTAssertTrue(reading().belongs(to: configuration(), now: now))
        XCTAssertFalse(reading(startOffset: 3600).belongs(to: configuration(), now: now))
        XCTAssertFalse(reading().belongs(to: configuration(), now: start))
        XCTAssertFalse(reading(seconds: 1).belongs(to: configuration(), now: now))
    }
    func testIdentityDoesNotDependOnWallClockDriftOrGlucoseValue() {
        XCTAssertEqual(reading().id, reading(mgDl: 101, startOffset: 2).id)
        XCTAssertNotEqual(reading().id, reading(seconds: 4900).id)
    }
    func testRecordsRoundTripWithoutLosingMeasurementIdentity() throws {
        let source = try [reading(), reading(seconds: 4900)].map { try XCTUnwrap($0.asDirectWatchBgReading()) }
        let restored = try JSONDecoder().decode([DirectWatchBgReading].self, from: JSONEncoder().encode(source))
        XCTAssertEqual(restored, source)
        XCTAssertEqual(Set(restored.map(\.id)).count, 2)
    }

    func testLibre3LivePacketDoesNotFillAnInferredFiveMinuteGap() {
        let cutoff = start.addingTimeInterval(4 * 60 + 50)
        let live = GlucoseData(timeStamp: start.addingTimeInterval(60), glucoseLevelRaw: 100)
        XCTAssertFalse(live.fillsHistoricalGap(for: .Libre3, slotCutoff: cutoff))
        XCTAssertTrue(live.fillsHistoricalGap(for: .dexcomG7, slotCutoff: cutoff))

        let historical = GlucoseData(timeStamp: start, glucoseLevelRaw: 100, backfilledAt: start.addingTimeInterval(120))
        XCTAssertTrue(historical.fillsHistoricalGap(for: .Libre3, slotCutoff: cutoff))
    }

    func testLibre2WatchHistoryCanFillARecentGapWithoutChangingPhoneBackfill() {
        let measuredAt = start.addingTimeInterval(60)
        let cutoff = start
        let historical = GlucoseData(timeStamp: measuredAt, glucoseLevelRaw: 100, backfilledAt: start.addingTimeInterval(120))
        XCTAssertFalse(historical.fillsHistoricalGap(for: .Libre2, slotCutoff: cutoff))
        historical.valueIsFromWatch = true
        XCTAssertTrue(historical.fillsHistoricalGap(for: .Libre2, slotCutoff: cutoff))

        let live = GlucoseData(timeStamp: start, glucoseLevelRaw: 100)
        live.valueIsFromWatch = true
        XCTAssertFalse(live.fillsHistoricalGap(for: .Libre2, slotCutoff: cutoff))
    }

    func testLibre3WatchPacketUsesNativeHistoryFlagAcrossSync() throws {
        let sampled = start
        let arrival = sampled.addingTimeInterval(60)
        let reading = DirectWatchBgReading(id: "libre3:1", physicalSensorSessionId: "libre3",
                                           timeStamp: sampled, mgDl: 100, overlapWindow: 30,
                                           watchCollectedAt: arrival, watchBackfilled: true)
        let decoded = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(reading))
        XCTAssertTrue(decoded.isWatchBackfill)
        XCTAssertEqual(decoded.timeStamp, sampled)
        XCTAssertEqual(decoded.watchCollectedAt, arrival)

        var live = decoded
        live.watchBackfilled = false
        live.watchCollectedAt = sampled.addingTimeInterval(600)
        XCTAssertFalse(live.isWatchBackfill)
    }

    func testWatchLogSnapshotPreservesRecentCompleteUTF8Lines() {
        let data = DirectWatchLogReply.snapshot(lines: ["old entry", "café", "new"], limit: 10)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "café\nnew\n")
        XCTAssertEqual(data.count, 10)
    }

    func testWatchBackfillUsesWatchCollectionTimeRatherThanPhoneSyncTime() throws {
        var collected = try XCTUnwrap(reading().asDirectWatchBgReading())
        collected.watchCollectedAt = collected.timeStamp.addingTimeInterval(5 * 60 - 1)
        XCTAssertFalse(collected.isWatchBackfill)
        collected.watchCollectedAt = collected.timeStamp.addingTimeInterval(5 * 60)
        XCTAssertTrue(collected.isWatchBackfill)
        let restored = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(collected))
        XCTAssertEqual(restored.watchCollectedAt, collected.watchCollectedAt)
        var legacyPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(collected)) as? [String: Any])
        legacyPayload.removeValue(forKey: "watchCollectedAt")
        let legacy = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONSerialization.data(withJSONObject: legacyPayload))
        XCTAssertNil(legacy.watchCollectedAt)
        XCTAssertFalse(legacy.isWatchBackfill)
    }

    func testG7RequiresCodeAndASeparateSlot() {
        var g7 = DirectWatchConfiguration(transmitterID: "DXCM1234", slot: 3, isAnubis: false,
                                       sensorStartDate: start, isMgDl: true, low: 70, high: 180,
                                       family: .g7, pairingCode: "1234")
        XCTAssertTrue(g7.isValid(phoneSlot: 2))
        XCTAssertFalse(g7.isValid(phoneSlot: 3))
        g7.pairingCode = nil
        XCTAssertFalse(g7.isValid(phoneSlot: 2))
        g7.pairingCode = "12A4"
        XCTAssertFalse(g7.isValid(phoneSlot: 2))
    }

    func testExistingG6ConfigurationDecodesAsG6() throws {
        let restored = try JSONDecoder().decode(DirectWatchConfiguration.self,
                                                from: JSONEncoder().encode(configuration()))
        XCTAssertEqual(restored.transmitterFamily, .g6)
        XCTAssertNil(restored.pairingCode)
    }

    func testG7PrimaryGlucoseRejectsCachedStatusAndWrongSensorSession() {
        let receivedAt = start.addingTimeInterval(2005)
        let config = DirectWatchConfiguration(transmitterID: "DXCM1234", slot: 3, isAnubis: false,
                                          sensorStartDate: start, isMgDl: true, low: 70, high: 180,
                                          family: .g7, pairingCode: "1234")
        var packet = Data([0x4e, 0x00, 0xd5, 0x07, 0x00, 0x00, 0x09, 0x00, 0x00, 0x01,
                           0x05, 0x00, 0x61, 0x00, 0x06, 0x01, 0xff, 0xff, 0x0e])
        let reading = DexcomG7WatchProtocol.reading(packet, configuration: config, receivedAt: receivedAt)
        XCTAssertEqual(reading?.mgDl, 97)
        XCTAssertEqual(reading?.measuredAt, start.addingTimeInterval(2000))
        XCTAssertEqual(reading?.sensorStartDate, start)
        XCTAssertEqual(reading?.family, .g7)
        packet[1] = 0x80
        XCTAssertNil(DexcomG7WatchProtocol.reading(packet, configuration: config, receivedAt: receivedAt))
        packet[1] = 0
        packet[14] = 0x12
        XCTAssertNil(DexcomG7WatchProtocol.reading(packet, configuration: config, receivedAt: receivedAt))
        packet[14] = 6
        var wrongSession = config
        wrongSession.sensorStartDate = start.addingTimeInterval(3600)
        XCTAssertNil(DexcomG7WatchProtocol.reading(packet, configuration: wrongSession, receivedAt: receivedAt))
    }

    func testLegacyMessagesRemainUsableWhileDevicesUpdateSeparately() {
        let payload: [String: Any] = ["g6WatchRevision": 1.0, "directWatchRevision": 2.0,
                                      "g6WatchEnabled": true, "requestWatchUpdate": "bgReadings"]
        let normalized = DirectWatchCompatibility.normalized(payload)
        XCTAssertEqual(normalized["directWatchRevision"] as? Double, 2)
        XCTAssertEqual(normalized["directWatchEnabled"] as? Bool, true)
        XCTAssertEqual(normalized["requestWatchUpdate"] as? String, "bgReadings")

        let readings = Data([1, 2, 3])
        let outgoing = DirectWatchCompatibility.outgoing(["directWatchReadings": readings])
        XCTAssertEqual(outgoing["directWatchReadings"] as? Data, readings)
        XCTAssertEqual(outgoing["g6WatchReadings"] as? Data, readings)
        XCTAssertEqual(DirectWatchCompatibility.normalized(["g6WatchAcknowledged": ["sample"]])["directWatchAcknowledged"] as? [String], ["sample"])
    }

    func testSettingsMigrationKeepsConfigurationAndDoesNotRestoreRemovedSetup() throws {
        let suite = "DirectWatchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = try JSONEncoder().encode(configuration(slot: 3, anubis: true))
        defaults.set(data, forKey: "g6Watch.configuration.v1")
        defaults.set("8ABCDE", forKey: "g6Watch.pausedPhoneTransmitter")
        defaults.set(12.0, forKey: "g6Watch.configurationRevision")
        defaults.set(start, forKey: "g6Watch.lastCollectedDate")
        defaults.set(start.addingTimeInterval(60), forKey: DirectWatchSettings.lastCollectedDateKey)

        DirectWatchCompatibility.migrateSettings(in: defaults)
        XCTAssertEqual(defaults.data(forKey: DirectWatchSettings.configurationKey), data)
        XCTAssertEqual(defaults.string(forKey: DirectWatchSettings.pausedKey), "8ABCDE")
        XCTAssertEqual(defaults.double(forKey: DirectWatchSettings.revisionKey), 12)
        XCTAssertEqual(defaults.object(forKey: DirectWatchSettings.lastCollectedDateKey) as? Date, start.addingTimeInterval(60))
        defaults.removeObject(forKey: DirectWatchSettings.configurationKey)
        DirectWatchCompatibility.migrateSettings(in: defaults)
        XCTAssertNil(defaults.object(forKey: DirectWatchSettings.configurationKey))
    }

    func testFileMigrationPreservesPendingReadingsAndExistingCurrentStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = try JSONEncoder().encode([XCTUnwrap(reading().asDirectWatchBgReading())])
        let legacy = directory.appendingPathComponent("G6WatchCollector.json")
        try pending.write(to: legacy)
        let migrated = DirectWatchCompatibility.collectorStoreURL(in: directory)
        XCTAssertEqual(migrated.lastPathComponent, "DirectWatchCollector.json")
        XCTAssertEqual(try Data(contentsOf: migrated), pending)
        XCTAssertEqual(try Data(contentsOf: legacy), pending)
        let current = try JSONEncoder().encode([XCTUnwrap(reading(seconds: 4900).asDirectWatchBgReading())])
        try current.write(to: migrated)
        XCTAssertEqual(try Data(contentsOf: DirectWatchCompatibility.collectorStoreURL(in: directory)), current)
    }

    func testDelayedBatchCannotMoveLatestWatchReadingBackwards() throws {
        let suite = "DirectWatchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let newer = start.addingTimeInterval(600)
        DirectWatchSettings.recordContact(latestReadingAt: newer, now: newer, in: defaults)
        DirectWatchSettings.recordContact(latestReadingAt: start, now: newer.addingTimeInterval(60), in: defaults)
        XCTAssertEqual(defaults.object(forKey: DirectWatchSettings.lastCollectedDateKey) as? Date, newer)
        XCTAssertEqual(defaults.object(forKey: DirectWatchSettings.lastContactDateKey) as? Date, newer.addingTimeInterval(60))
        DirectWatchSettings.recordContact(latestReadingAt: newer.addingTimeInterval(3600), now: newer, in: defaults)
        XCTAssertEqual(defaults.object(forKey: DirectWatchSettings.lastCollectedDateKey) as? Date, newer)
    }


    func testBluetoothIdentityIsIndependentOfSensorAndDisplayConfiguration() {
        let original = configuration(slot: 3, anubis: true)
        var updated = original
        updated.sensorStartDate = start.addingTimeInterval(3600)
        updated.low = 80
        updated.isMgDl = false
        XCTAssertEqual(updated.connectionIdentity, original.connectionIdentity)
        updated = configuration(slot: 1, anubis: true)
        XCTAssertNotEqual(updated.connectionIdentity, original.connectionIdentity)
        updated = original
        updated.family = .g7
        XCTAssertNotEqual(updated.connectionIdentity, original.connectionIdentity)
    }


    func testExistingGlucoseStoresMigrateWithOriginsAndValuesPreserved() throws {
        for sourceVersion in ["32", "33 Watch", "34", "35"] {
            let modelDirectory = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
            let oldModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v\(sourceVersion).mom")))
            let currentModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v36.mom")))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("Readings.sqlite")

            let oldCoordinator = NSPersistentStoreCoordinator(managedObjectModel: oldModel)
            let oldStore = try oldCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
            let oldContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            oldContext.persistentStoreCoordinator = oldCoordinator
            try oldContext.performAndWait {
                let value = NSEntityDescription.insertNewObject(forEntityName: "BgReading", into: oldContext)
                value.setValue("existing-reading", forKey: "id")
                value.setValue(start, forKey: "timeStamp")
                value.setValue(false, forKey: "calibrationFlag")
                value.setValue(false, forKey: "hideSlope")
                value.setValue(100.0, forKey: "calculatedValue")
                if sourceVersion != "32" {
                    value.setValue(true, forKey: "valueIsFromWatch")
                    value.setValue(start.addingTimeInterval(10), forKey: "watchReceivedAt")
                    if ["34", "35"].contains(sourceVersion) { value.setValue(start.addingTimeInterval(5), forKey: "watchCollectedAt") }
                }
                try oldContext.save()
            }
            try oldCoordinator.remove(oldStore)

            let currentCoordinator = NSPersistentStoreCoordinator(managedObjectModel: currentModel)
            let currentStore = try currentCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url,
                options: [NSMigratePersistentStoresAutomaticallyOption: true, NSInferMappingModelAutomaticallyOption: true])
            defer { try? currentCoordinator.remove(currentStore) }
            let currentContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            currentContext.persistentStoreCoordinator = currentCoordinator
            try currentContext.performAndWait {
                let values = try currentContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "BgReading"))
                let value = try XCTUnwrap(values.first)
                XCTAssertEqual(values.count, 1)
                XCTAssertEqual(value.value(forKey: "id") as? String, "existing-reading")
                XCTAssertEqual(value.value(forKey: "calculatedValue") as? Double, 100)
                XCTAssertEqual(value.value(forKey: "valueIsFromWatch") as? Bool, sourceVersion != "32")
                XCTAssertEqual(value.value(forKey: "watchReceivedAt") as? Date, sourceVersion != "32" ? start.addingTimeInterval(10) : nil)
                XCTAssertEqual(value.value(forKey: "watchCollectedAt") as? Date, ["34", "35"].contains(sourceVersion) ? start.addingTimeInterval(5) : nil)
            }
        }
    }


    func testConfigurationRevisionsStayOrderedWhenTheClockMovesBackwards() throws {
        let suite = "DirectWatchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(start.timeIntervalSince1970 + 1000, forKey: "g6Watch.configurationRevision")
        DirectWatchSettings.advanceRevision(now: start, in: defaults)
        let first = defaults.double(forKey: DirectWatchSettings.revisionKey)
        XCTAssertEqual(first, start.timeIntervalSince1970 + 1001)
        DirectWatchSettings.advanceRevision(now: start.addingTimeInterval(-3600), in: defaults)
        XCTAssertEqual(defaults.double(forKey: DirectWatchSettings.revisionKey), first + 1)
    }

}


extension DirectWatchBridgeTests {
    func testWatchLogRequestIdentifierSurvivesCompatibilityAliases() {
        let id = UUID().uuidString
        let request = DirectWatchCompatibility.outgoing(["directWatchRequestLogs": true, "directWatchLogRequestID": id])
        XCTAssertEqual(request["g6WatchLogRequestID"] as? String, id)
        let legacyResponse = DirectWatchCompatibility.normalized(["g6WatchLog": true, "g6WatchLogRequestID": id])
        XCTAssertEqual(legacyResponse["directWatchLog"] as? Bool, true)
        XCTAssertEqual(legacyResponse["directWatchLogRequestID"] as? String, id)
        let manualResponse = DirectWatchCompatibility.normalized(["g6WatchLog": true])
        XCTAssertEqual(manualResponse["directWatchLog"] as? Bool, true)
        XCTAssertNil(manualResponse["directWatchLogRequestID"])
    }
}


extension DirectWatchBridgeTests {
    func testLiveWatchLogRepliesReassembleCompleteLargeLogWithinMessageLimit() throws {
        let original = Data((0..<100_003).map { UInt8($0 % 251) })
        let id = UUID().uuidString
        var received = Data()
        var total: Int?
        var replies = 0
        while received.count < original.count {
            let reply = try XCTUnwrap(DirectWatchLogReply.payload(data: original, requestID: id, offset: received.count))
            let wire = DirectWatchCompatibility.outgoing(reply)
            let encoded = try PropertyListSerialization.data(fromPropertyList: wire, format: .binary, options: 0)
            XCTAssertLessThan(encoded.count, 65_536)
            let assembled = try XCTUnwrap(DirectWatchLogReply.append(wire, requestID: id, to: received, totalBytes: total))
            received = assembled.data
            total = assembled.totalBytes
            replies += 1
        }
        XCTAssertGreaterThan(replies, 1)
        XCTAssertEqual(received, original)
        XCTAssertEqual(total, original.count)
    }

    func testLiveWatchLogRejectsMissingMismatchedAndMalformedChunks() throws {
        let id = UUID().uuidString
        let data = Data(repeating: 42, count: 40_000)
        let first = try XCTUnwrap(DirectWatchLogReply.payload(data: data, requestID: id, offset: 0))
        XCTAssertNil(DirectWatchLogReply.append(first, requestID: "other-request", to: Data(), totalBytes: nil))
        XCTAssertNil(DirectWatchLogReply.append([:], requestID: id, to: Data(), totalBytes: nil))
        XCTAssertNil(DirectWatchLogReply.append(first, requestID: id, to: Data([42]), totalBytes: nil))
        XCTAssertNil(DirectWatchLogReply.append(first, requestID: id, to: Data(), totalBytes: data.count + 1))
        var invalid = first
        invalid[DirectWatchLogReply.totalBytesKey] = DirectWatchLogReply.maximumBytes + 1
        XCTAssertNil(DirectWatchLogReply.append(invalid, requestID: id, to: Data(), totalBytes: nil))
        invalid = first
        invalid[DirectWatchLogReply.dataKey] = Data()
        XCTAssertNil(DirectWatchLogReply.append(invalid, requestID: id, to: Data(), totalBytes: nil))
        XCTAssertNil(DirectWatchLogReply.payload(data: data, requestID: id, offset: -1))
        XCTAssertNil(DirectWatchLogReply.payload(data: data, requestID: id, offset: data.count))
        XCTAssertNil(DirectWatchLogReply.payload(data: Data(), requestID: id, offset: 0))
    }

    func testWatchDiagnosticsBelongToMatchingPeripheralAndIncludeTimestampedStatus() throws {
        let suite = "WatchDiagnostics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(DirectWatchSettings.diagnosticLines(transmitterID: "8ABCDE", family: .g6, reachable: false, in: defaults),
                       ["Direct to Watch: not configured"])
        let configured = configuration(slot: 3)
        defaults.set(try JSONEncoder().encode(configured), forKey: DirectWatchSettings.configurationKey)
        defaults.set(try JSONEncoder().encode(DirectWatchCollectionControl(connection: configured.connectionIdentity, isPaused: true)),
                     forKey: DirectWatchSettings.collectionControlKey)
        defaults.set("Waiting for transmitter", forKey: DirectWatchSettings.lastStatusKey)
        defaults.set(start, forKey: DirectWatchSettings.lastStatusDateKey)
        defaults.set(start, forKey: DirectWatchSettings.lastContactDateKey)
        defaults.set("Test suspension", forKey: DirectWatchSettings.unavailableReasonKey)
        defaults.set(configured.transmitterID, forKey: DirectWatchSettings.pausedKey)
        let lines = DirectWatchSettings.diagnosticLines(transmitterID: configured.transmitterID, family: .g6, reachable: true, in: defaults)
        XCTAssertTrue(lines.contains("Watch Bluetooth slot: 3 (0x03)"))
        XCTAssertTrue(lines.contains("Watch collection paused: true"))
        XCTAssertTrue(lines.contains("Watch collection suspended: true"))
        XCTAssertTrue(lines.contains("Watch suspension reason: Test suspension"))
        XCTAssertTrue(lines.contains("Watch reachable now: true"))
        XCTAssertTrue(lines.contains("Watch last reported status: Waiting for transmitter"))
        XCTAssertTrue(lines.contains("Watch status received: \(ISO8601DateFormatter().string(from: start))"))
        XCTAssertTrue(lines.contains("Watch last reading: nil"))
        XCTAssertTrue(lines.contains("iPhone BLE collection paused for Watch testing: true"))
        XCTAssertEqual(DirectWatchSettings.diagnosticLines(transmitterID: configured.transmitterID, family: .g7, reachable: true, in: defaults),
                       ["Direct to Watch: not configured for this peripheral"])
        XCTAssertEqual(DirectWatchSettings.diagnosticLines(transmitterID: "other-sensor", family: .g6, reachable: true, in: defaults),
                       ["Direct to Watch: not configured for this peripheral"])
        var g7 = configured
        g7.family = .g7
        defaults.set(try JSONEncoder().encode(g7), forKey: DirectWatchSettings.configurationKey)
        let g7Lines = DirectWatchSettings.diagnosticLines(transmitterID: g7.transmitterID, family: .g7, reachable: false, in: defaults)
        XCTAssertEqual(g7Lines.first, "Direct to Watch: configured")
        XCTAssertTrue(g7Lines.contains("Watch collection paused: false"))
        XCTAssertTrue(g7Lines.contains("Watch reachable now: false"))
    }
}

extension DirectWatchBridgeTests {
    func testLibre3GrantProfileContainsNoReconnectSecretsAndRejectsChangedPairing() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let binding = DirectWatchPolicyControls.Binding(watchID: "watch", deviceID: "sensor", sensorSessionID: "session")
        var record = Libre3PairingRecord(
            serial: "sensor", receiverID: 42, blePIN: Data([1, 2, 3, 4]),
            phase5Key: Data(repeating: 0xA7, count: 16), cryptoVersion: 1, bleAddress: "01:02:03:04:05:06",
            firmware: "test", generation: 1, wearMinutes: 20_160, warmupMinutes: 60,
            startedAt: start, nfcCompleted: true, authenticated: true
        )
        let profile = try XCTUnwrap(DirectWatchLibre3Profile(binding: binding, record: record))
        let encoded = try JSONEncoder().encode(profile)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(keys.keys), ["binding", "sensorStartDate", "credentialID"])
        XCTAssertTrue(profile.matches(record))
        XCTAssertEqual(DirectWatchLibre3Profile.decode(encoded, binding: binding), profile)
        XCTAssertNil(DirectWatchLibre3Profile.decode(encoded, binding: .init(watchID: "other", deviceID: "sensor", sensorSessionID: "session")))
        record.lastLifeCount = 100
        XCTAssertTrue(profile.matches(record))
        record.blePIN = Data([4, 3, 2, 1])
        XCTAssertFalse(profile.matches(record))
        record.phase5Key = nil
        XCTAssertNil(DirectWatchLibre3Profile(binding: binding, record: record))
    }

    func testLegacyDexcomReadingRetainsItsWireIdentityAndUploadFlags() throws {
        let original = DirectWatchReading(
            transmitterID: "8ABCDEF", sensorStartCounter: 100, sensorStartDate: start,
            transmitterSeconds: 400, measuredAt: start.addingTimeInterval(300), mgDl: 109, state: 6,
            collectedAt: start.addingTimeInterval(330), collectionSessionID: UUID(), watchNightscoutOwned: true
        )
        var reading = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(reading.id, original.id)
        XCTAssertEqual(reading.watchCollectedAt, original.collectedAt)
        XCTAssertEqual(reading.collectionSessionId, original.collectionSessionID)
        XCTAssertEqual(reading.watchNightscoutOwned, true)
        reading.watchDexcomShareOwned = true
        let legacy = try JSONDecoder().decode(DirectWatchReading.self, from: JSONEncoder().encode(reading))
        XCTAssertEqual(legacy.id, original.id)
        XCTAssertEqual(legacy.watchDexcomShareOwned, true)
    }
}

extension DirectWatchBridgeTests {
    private func libreShareGrant() -> DirectWatchPolicyControls.Grant.ID {
        .init(standby: .init(binding: .init(watchID: "test-watch", deviceID: "libre-sensor", sensorSessionID: "sensor-session"),
                             generation: UUID(), revision: 1), generation: UUID(), sequence: 1)
    }

    func testLibreStalledReconnectWaitsFiveMinutesAndRearmsOnlyForFreshWatchGlucose() {
        let collectedAt = start.addingTimeInterval(60)
        for sensor in ["libre2", "libre3"] {
            let first = DirectWatchBgReading(id: "\(sensor):100", physicalSensorSessionId: sensor,
                                            timeStamp: start, mgDl: 100, overlapWindow: 30,
                                            watchCollectedAt: collectedAt, watchBackfilled: false)
            let nextCollection = collectedAt.addingTimeInterval(360)
            let backfill = DirectWatchBgReading(id: "\(sensor):99", physicalSensorSessionId: sensor,
                                               timeStamp: start.addingTimeInterval(-60), mgDl: 100, overlapWindow: 30,
                                               watchCollectedAt: nextCollection, watchBackfilled: true)
            let next = DirectWatchBgReading(id: "\(sensor):106", physicalSensorSessionId: sensor,
                                           timeStamp: start.addingTimeInterval(360), mgDl: 100, overlapWindow: 30,
                                           watchCollectedAt: nextCollection, watchBackfilled: false)
            XCTAssertNil(DirectWatchSingleLinkPolicy.stalledReconnectDeadline(
                isReconnecting: false, lastFreshReading: first, attemptedForReadingID: nil))
            XCTAssertEqual(DirectWatchSingleLinkPolicy.stalledReconnectDeadline(
                isReconnecting: true, lastFreshReading: first, attemptedForReadingID: nil), collectedAt.addingTimeInterval(300))
            XCTAssertNil(DirectWatchSingleLinkPolicy.stalledReconnectDeadline(
                isReconnecting: true, lastFreshReading: first, attemptedForReadingID: first.id))
            XCTAssertNil(DirectWatchSingleLinkPolicy.stalledReconnectDeadline(
                isReconnecting: true, lastFreshReading: backfill, attemptedForReadingID: first.id))
            XCTAssertEqual(DirectWatchSingleLinkPolicy.stalledReconnectDeadline(
                isReconnecting: true, lastFreshReading: next, attemptedForReadingID: first.id), nextCollection.addingTimeInterval(300))
        }
    }

    func testLibreSyncPrefersCurrentSensorAndSkipsUnacknowledgedRowsUntilRetry() {
        let oldSensorReadings = (0..<ConstantsDirectWatch.maximumSyncBatchReadings).map { index in
            DirectWatchBgReading(id: "old:\(index)", physicalSensorSessionId: "old", timeStamp: start.addingTimeInterval(-Double(index + 1) * 60),
                                 mgDl: 100, overlapWindow: 30)
        }
        let live = DirectWatchBgReading(id: "current:2", physicalSensorSessionId: "current", timeStamp: start,
                                        mgDl: 100, overlapWindow: 30)
        let backfill = DirectWatchBgReading(id: "current:1", physicalSensorSessionId: "current", timeStamp: start.addingTimeInterval(-60),
                                            mgDl: 101, overlapWindow: 30, watchBackfilled: true)
        let readings = [live, backfill] + oldSensorReadings
        let pending = Set(readings.map(\.id))

        XCTAssertEqual(DirectWatchSingleLinkPolicy.pendingSyncBatch(
            readings, pendingIDs: pending, deferredIDs: [], preferredSensorID: "current", now: start
        ).map(\.id), [live.id, backfill.id])
        XCTAssertEqual(DirectWatchSingleLinkPolicy.pendingSyncBatch(
            readings, pendingIDs: pending, deferredIDs: [live.id], preferredSensorID: "current", now: start
        ).map(\.id), [backfill.id])
        XCTAssertEqual(DirectWatchSingleLinkPolicy.pendingSyncBatch(
            readings, pendingIDs: pending, deferredIDs: Set([live.id, backfill.id]), preferredSensorID: "current", now: start
        ).map(\.id), oldSensorReadings.map(\.id))
    }

    @MainActor func testLibreResetRequiresReleaseAndTheSameWatchGrant() async {
        let id = libreShareGrant()
        var grant: DirectWatchPolicyControls.Grant? = .watch(id, .collecting)
        var discoveryStarts = 0

        let unconfirmed = await DirectWatchSingleLinkPolicy.resetWatchConnection(
            id, current: { grant }, hasCurrentRadio: { true }, prepare: { false },
            startDiscovery: {
                discoveryStarts += 1
                return true
            }
        )
        XCTAssertFalse(unconfirmed)
        XCTAssertEqual(discoveryStarts, 0)

        let superseded = await DirectWatchSingleLinkPolicy.resetWatchConnection(
            id, current: { grant }, hasCurrentRadio: { true },
            prepare: {
                grant = nil
                return true
            },
            startDiscovery: {
                discoveryStarts += 1
                return true
            }
        )
        XCTAssertFalse(superseded)
        XCTAssertEqual(discoveryStarts, 0)

        grant = .watch(id, .collecting)
        let confirmed = await DirectWatchSingleLinkPolicy.resetWatchConnection(
            id, current: { grant }, hasCurrentRadio: { true }, prepare: { true },
            startDiscovery: {
                discoveryStarts += 1
                return true
            }
        )
        XCTAssertTrue(confirmed)
        XCTAssertEqual(discoveryStarts, 1)
    }

    @MainActor func testQueuedStandbyWaitsForMatchingWatchReceipt() async throws {
        let id = libreShareGrant().standby
        let request = try DirectWatchMessages.StandbyRequest(action: .prepare, id: id)
        var saved: DirectWatchPolicyControls.Standby?

        let queued = try await DirectWatchSingleLinkPolicy.updateWatchStandby(
            .prepare, candidate: id, current: nil, phoneGrant: nil, canExchange: true,
            readSelection: { (id.binding, id.generation) },
            save: { saved = $0 },
            exchange: { action, requestedID in
                XCTAssertEqual(action, .prepare)
                XCTAssertEqual(requestedID, id)
                XCTAssertEqual(saved?.state, .pending)
                return .queued
            }
        )

        XCTAssertTrue(queued)
        let pending = try XCTUnwrap(saved)
        XCTAssertEqual(pending.state, .pending)
        let stale = try DirectWatchMessages.StandbyRequest(action: .prepare, id: libreShareGrant().standby)
        XCTAssertNil(request.receipt(in: stale.payload))
        let receipt = try XCTUnwrap(request.receipt(in: request.reply(after: .standbySaved(id))))
        XCTAssertNil(DirectWatchPolicyControls.recordReadiness(receipt, for: pending, selectedBinding: nil))
        XCTAssertEqual(DirectWatchPolicyControls.recordReadiness(receipt, for: pending, selectedBinding: id.binding)?.state, .ready)
    }

    @MainActor func testRemovingStandbyStillRequiresLiveConfirmation() async throws {
        let id = libreShareGrant().standby
        let ready = DirectWatchPolicyControls.Standby(id: id, state: .ready)
        do {
            _ = try await DirectWatchSingleLinkPolicy.updateWatchStandby(
                .remove, candidate: nil, current: ready, phoneGrant: nil, canExchange: true,
                readSelection: { (id.binding, id.generation) },
                save: { _ in XCTFail("Should not save a removal without a receipt") },
                exchange: { _, _ in .queued }
            )
            XCTFail("Expected unconfirmed removal")
        } catch DirectWatchSingleLinkPolicy.StandbyError.unconfirmed {}
    }

    func testReturningLibreCollectionKeepsTheWatchConnectionPrepared() {
        let id = libreShareGrant()
        let standby = DirectWatchPolicyControls.Standby(id: id.standby, state: .ready)
        let watch = DirectWatchSingleLinkPolicy.watchStatus(
            standby: standby, watchGrant: .watch(id, .returned(resumeData: Data([1]))), pending: nil,
            hasCompetingConfiguredBinding: false, hasConfiguration: false, configuredDeviceID: nil,
            hasMatchingRadio: false, canRetryColdReturn: false, storageFailed: false,
            confirmedStandbyGeneration: id.standby.generation
        )
        let phone = DirectWatchSingleLinkPolicy.phoneStatus(
            selectedBinding: id.standby.binding, standby: standby, phoneGrant: .phone(id, .returned(confirmed: true)),
            canPrepareBinding: true, isBusy: false
        )

        XCTAssertTrue(watch.showsSingleLinkControls)
        XCTAssertTrue(watch.isInStandby)
        XCTAssertFalse(watch.canCollect)
        XCTAssertTrue(phone.isPrepared)
        XCTAssertEqual(phone.phase, .returned)
    }

    func testDisconnectedLibreStandbyHidesTheWatchPageAndSwitchControls() {
        let id = libreShareGrant()
        let standby = DirectWatchPolicyControls.Standby(id: id.standby, state: .ready)
        let phone = DirectWatchSingleLinkPolicy.phoneStatus(
            selectedBinding: nil, standby: standby, phoneGrant: nil,
            canPrepareBinding: false, isBusy: false, matchesSavedDevice: true
        )
        XCTAssertTrue(phone.isPrepared)
        XCTAssertEqual(phone.phase, .suspended)
        XCTAssertFalse(phone.canPrepare)
        XCTAssertTrue(phone.canRemove)
        XCTAssertFalse(phone.handoff.enabled)

        func watchStatus(confirmedGeneration: UUID?) -> DirectWatchSingleLinkPolicy.WatchStatus {
            DirectWatchSingleLinkPolicy.watchStatus(
                standby: standby, watchGrant: nil, pending: nil, hasCompetingConfiguredBinding: false,
                hasConfiguration: false, configuredDeviceID: nil, hasMatchingRadio: false,
                canRetryColdReturn: false, storageFailed: false, confirmedStandbyGeneration: confirmedGeneration
            )
        }
        let disconnected = watchStatus(confirmedGeneration: nil)
        XCTAssertFalse(disconnected.showsSingleLinkControls)
        XCTAssertFalse(disconnected.isInStandby)
        XCTAssertNil(disconnected.handoffRequest)
        XCTAssertFalse(watchStatus(confirmedGeneration: UUID()).showsSingleLinkControls)
        let reconnected = watchStatus(confirmedGeneration: id.standby.generation)
        XCTAssertTrue(reconnected.showsSingleLinkControls)
        XCTAssertTrue(reconnected.isInStandby)
        XCTAssertNotNil(reconnected.handoffRequest)
    }

    func testLibreWatchConnectionRemainsVisibleWhenTheWatchOwnsTheLink() {
        let id = libreShareGrant()
        let ready = DirectWatchPolicyControls.Standby(id: id.standby, state: .ready)
        let removed = DirectWatchPolicyControls.Standby(id: id.standby, state: .removed)

        XCTAssertTrue(DirectWatchSingleLinkPolicy.showsWatchConnection(
            standby: ready, watchGrant: .watch(id, .collecting), confirmedStandbyGeneration: nil
        ))
        XCTAssertFalse(DirectWatchSingleLinkPolicy.showsWatchConnection(
            standby: removed, watchGrant: nil, confirmedStandbyGeneration: id.standby.generation
        ))
    }

    func testLibreStandbyRequiresTheActiveSensorAndSelectedWatchForPresentation() {
        let id = libreShareGrant()
        let binding = id.standby.binding
        let ready = DirectWatchPolicyControls.Standby(id: id.standby, state: .ready)
        func confirmed(_ standby: DirectWatchPolicyControls.Standby, grant: DirectWatchPolicyControls.Grant? = nil,
                       sensorID: String? = binding.sensorSessionID, watchID: String? = binding.watchID) -> Bool {
            DirectWatchSingleLinkPolicy.confirmedStandby(
                standby, phoneGrant: grant, activeSensorID: sensorID, selectedWatchID: watchID
            ) != nil
        }

        XCTAssertTrue(confirmed(ready))
        XCTAssertTrue(confirmed(ready, grant: .phone(id, .returned(confirmed: true))))
        XCTAssertFalse(confirmed(ready, sensorID: nil))
        XCTAssertFalse(confirmed(ready, sensorID: "different sensor"))
        XCTAssertFalse(confirmed(ready, watchID: "different watch"))
        XCTAssertFalse(confirmed(.init(id: id.standby, state: .pending)))
        XCTAssertFalse(confirmed(.init(id: id.standby, state: .removed)))
        XCTAssertFalse(confirmed(ready, grant: .phone(id, .revoking)))
        XCTAssertFalse(confirmed(ready, grant: .phone(id, .revoked)))
    }

    @MainActor func testSwitchKeepsPhoneCollectingUntilWatchReady() async throws {
        let id = libreShareGrant()
        let standby = DirectWatchPolicyControls.Standby(id: id.standby, state: .ready)
        let request = try XCTUnwrap(DirectWatchSingleLinkPolicy.phoneOutboundRequest(for: standby, current: nil))
        var saved: DirectWatchPolicyControls.Grant?

        do {
            _ = try await DirectWatchSingleLinkPolicy.phoneHandoff(
                request, admission: .newGrant, fromWatch: false, preparation: standby, current: nil,
                generation: id.generation, effects: .init(
                    isCurrent: { $0 == saved }, saveNewGrant: { saved = $0 }, saveGrant: { saved = $0 },
                    requestReady: { readyID in
                        XCTAssertEqual(readyID, id)
                        return nil
                    },
                    releasePhone: { _, _ in
                        XCTFail("The iPhone must keep collecting before the Watch says it is ready")
                        return Data()
                    },
                    sendStart: { _, _ in
                        XCTFail("The Watch must not start without a confirmed iPhone release")
                        return nil
                    },
                    requestRelease: { _ in nil }, confirmReturn: { _ in nil }, resumePhone: { _, _ in false }
                )
            )
            XCTFail("Expected an unconfirmed switch")
        } catch DirectWatchSingleLinkPolicy.HandoffError.unconfirmed {}

        XCTAssertEqual(saved, .phone(id, .releasingPhone(resumeData: nil)))
        XCTAssertEqual(DirectWatchSingleLinkPolicy.phoneOutboundRequest(for: standby, current: saved), request)
    }

    @MainActor func testWatchSwitchRetriesDoNotReplayCommittedFeedback() {
        let id = libreShareGrant()
        let standby = DirectWatchPolicyControls.Standby(id: id.standby, state: .ready)
        let release = DirectWatchPolicyControls.Receipt.released(id, by: .phone, resumeData: Data([1]))
        var grant: DirectWatchPolicyControls.Grant?
        var starts = 0

        func startWatch() -> DirectWatchPolicyControls.Receipt? {
            DirectWatchSingleLinkPolicy.receiveStart(
                id, release: release, standby: standby, current: grant, canReceiveStart: true, radioIsLive: starts > 0,
                prepareAdapter: { _ in (attach: {}, start: { starts += 1 }) },
                save: {
                    grant = $0
                    return true
                }, refreshSettings: {}
            )
        }

        XCTAssertEqual(startWatch(), .started(id))
        XCTAssertEqual(startWatch(), .started(id))
        XCTAssertEqual(starts, 1)

        var returned = DirectWatchPolicyControls.Grant.watch(id, .returning(resumeData: Data([1])))
        var returnCommits = 0
        func confirmReturn() -> DirectWatchPolicyControls.Receipt? {
            DirectWatchSingleLinkPolicy.receiveReturnConfirmation(.returnConfirmed(id), current: returned, save: {
                returned = $0
                returnCommits += 1
                return true
            })
        }

        XCTAssertEqual(confirmReturn(), .returnConfirmed(id))
        XCTAssertEqual(confirmReturn(), .returnConfirmed(id))
        XCTAssertEqual(returnCommits, 1)
    }

    func testLibre3ReadyMessageAcceptsProvisioningOnlyOnReady() throws {
        let id = libreShareGrant()
        let ready = try DirectWatchMessages.GrantRequest(action: .ready, id: id, profile: Data([1]))
        var payload = ready.payload
        payload[DirectWatchLibre3Profile.credentialMessageKey] = Data([2])
        XCTAssertEqual(DirectWatchMessages.GrantRequest(payload: payload)?.id, id)
        payload[DirectWatchLibre3Profile.credentialMessageKey] = Data(repeating: 2, count: DirectWatchLibre3Profile.maximumProvisioningBytes + 1)
        XCTAssertNil(DirectWatchMessages.GrantRequest(payload: payload))

        var release = try DirectWatchMessages.GrantRequest(action: .release, id: id).payload
        release[DirectWatchLibre3Profile.credentialMessageKey] = Data([2])
        XCTAssertNil(DirectWatchMessages.GrantRequest(payload: release))
    }

    func testLibreGrantCarriesShareSettingsForAnyMasterSensor() throws {
        let suite = "libre-share-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.isMaster = true
        defaults.uploadReadingstoDexcomShare = true
        defaults.dexcomShareAccountName = "test-user"
        defaults.dexcomSharePassword = "test-password"
        defaults.dexcomShareUploadSerialNumber = "SM12345678"
        defaults.set(1.0, forKey: DirectWatchSettings.revisionKey)
        let (share, credentials) = DirectWatchPhoneSettings.dexcomShareConfiguration(defaults, cloudUploadEnabled: true)
        XCTAssertTrue(share.enabled)
        XCTAssertEqual(credentials?.username, "test-user")
        let (nightscout, nightscoutCredentials) = DirectWatchPhoneSettings.nightscoutConfiguration(defaults, cloudUploadEnabled: true)
        XCTAssertFalse(nightscout.enabled)
        let settings = DirectWatchMessages.GrantRequest.Settings(
            alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil),
            nightscout: nightscout, credentials: nightscout.enabled ? nightscoutCredentials : nil,
            dexcomShare: share, dexcomShareCredentials: credentials
        )
        let request = try DirectWatchMessages.GrantRequest(action: .settings, id: libreShareGrant(), settings: settings)
        XCTAssertEqual(DirectWatchMessages.GrantRequest(payload: request.payload)?.settings?.dexcomShare, share)
        defaults.isMaster = false
        let (disabled, omitted) = DirectWatchPhoneSettings.dexcomShareConfiguration(defaults, cloudUploadEnabled: true)
        XCTAssertFalse(disabled.enabled)
        XCTAssertNil(omitted)
    }

    @MainActor func testReturnedLibreGrantFinishesOnlyItsOwnedShareReadings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let username = "test-\(UUID().uuidString)"
        let baseURL = ConstantsDexcomShare.usBaseShareUrl
        let account = SHA256.hash(data: Data("\(baseURL)|\(username)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        defer {
            try? FileManager.default.removeItem(at: directory)
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.dexcomShare",
                           kSecAttrAccount: account] as CFDictionary)
        }
        let uploader = DirectWatchDexcomShareUploader(directory: directory) { request in
            let url = try XCTUnwrap(request.url)
            let body = url.path.contains("Account") ? Data("\"\(UUID().uuidString)\"".utf8) : Data()
            return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        uploader.collectionAllowsUpload = { false }
        let current = try shareUploadTestConfiguration(username: username, revision: 1, enabled: true)
        uploader.receiveConfiguration(current)
        for id in ["other", "returned"] {
            XCTAssertTrue(uploader.stageReading(id: id, timeStamp: start, mgDl: 120, collectedAt: start) { nil })
        }
        uploader.reconcileStagedReadings(committedIDs: ["other", "returned"])

        let grant = libreShareGrant()
        uploader.returnedGrantReadingIDs = { id, revision in id == grant && revision == 2 ? ["returned"] : nil }
        var returned = try shareUploadTestConfiguration(username: username, revision: 2, enabled: true)
        let encoded = try XCTUnwrap(returned[DirectWatchUploadSettings.dexcomShareConfigurationKey] as? Data)
        var configuration = try JSONDecoder().decode(DirectWatchDexcomShareConfiguration.self, from: encoded)
        configuration.returnedGrantID = grant
        returned[DirectWatchUploadSettings.dexcomShareConfigurationKey] = try JSONEncoder().encode(configuration)
        XCTAssertTrue(uploader.receiveConfiguration(returned, requirePersistence: true))
        try await waitForShareUpload(uploader)
        XCTAssertEqual(uploader.readingStatus(forId: "returned"), .uploaded)
        XCTAssertEqual(uploader.readingStatus(forId: "other"), .pending)
        XCTAssertFalse(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: false, phoneSyncDisabled: false))
    }
}
