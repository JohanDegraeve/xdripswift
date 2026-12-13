import CoreData
import Security
import XCTest
@testable import xdrip

final class Libre2Gen2Tests: XCTestCase {
    // Arbitrary keys for the simulated tag and its reader.
    private static let roots = Libre2Gen2RootKeys(
        sensorRoots: [Array(repeating: 0x11, count: 16), Array(repeating: 0x22, count: 16)],
        sessionRoots: [Array(repeating: 0x33, count: 16), Array(repeating: 0x44, count: 16)])

    @MainActor
    func testIssueReportIncludesCredentialStatusBeforePairing() throws {
        let data = try XCTUnwrap(Trace.getAppInfoFileAsData().0)
        let report = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(report.contains("Libre 2 Gen 2 credentials: " + Libre2Gen2CredentialStore.report()))
        XCTAssertTrue(report.contains("Libre 3 credentials: " + Libre3IdentityStore.report()))
    }

    func testDownloadsPublishedCredentialsAndReloadsFromKeychain() async throws {
        let service = "test.libre2gen2.roots." + UUID().uuidString
        let keychain = Libre3CredentialStore(service: service)
        defer { try? keychain.removeAll() }
        let status = SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "probe",
            kSecValueData as String: Data([1])
        ] as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            throw XCTSkip("This simulator build has no Keychain entitlement.")
        }
        XCTAssertEqual(status, errSecSuccess)

        let store = Libre2Gen2CredentialStore(service: service)
        let beforeDownload = try await store.cached()
        XCTAssertNil(beforeDownload)
        XCTAssertEqual(Libre2Gen2CredentialStore.report(service: service), "not downloaded")
        try keychain.write(Data([0]), account: "payload.1")
        XCTAssertEqual(Libre2Gen2CredentialStore.report(service: service), "Keychain payload failed validation")
        let downloaded: Libre2Gen2RootKeys
        do {
            downloaded = try await store.ensureAvailable(for: .nfc)
        } catch LibreCredentialDownload.DownloadError.unavailable {
            throw XCTSkip("No published Gen 2 credential gateway could be reached.")
        }
        XCTAssertNotNil(downloaded.credential(rootSlot: 1))
        XCTAssertNotNil(downloaded.credential(rootSlot: 2))

        let relaunched = Libre2Gen2CredentialStore(service: service)
        let report = Libre2Gen2CredentialStore.report(service: service)
        XCTAssertTrue(report.contains("validated in Keychain, source: gateway "))
        XCTAssertFalse(report.contains("unknown"))
        XCTAssertTrue(report.contains("https://"))
        XCTAssertTrue(report.contains("/N_77okRUfcI3lHxWJ0B3Zu1f5HMXTdIyl4TlvQ27xD8"))
        let cached = try await relaunched.ensureAvailable(for: .bluetooth)
        XCTAssertTrue(cached.sensorRoots == downloaded.sensorRoots)
        XCTAssertTrue(cached.sessionRoots == downloaded.sessionRoots)

        let trace = try XCTUnwrap(Trace.getTraceFilesInData().0.first)
        XCTAssertTrue(String(decoding: trace, as: UTF8.self).contains("Bluetooth using validated Keychain credentials without download"))

        // Older downloads have no source label. Never copy arbitrary Keychain labels into a report.
        let original = try XCTUnwrap(keychain.read("payload.1"))
        try keychain.write(original, account: "payload.1", label: "https://example.invalid/private")
        let redacted = Libre2Gen2CredentialStore.report(service: service)
        XCTAssertTrue(redacted.contains("source: unknown"))
        XCTAssertFalse(redacted.contains("private"))
    }

    func testDiagnosticURLsExcludeLoginQueryAndFragment() throws {
        let url = try XCTUnwrap(URL(string: "https://user:password@example.org:8443/path%20here?secret=123#fragment"))
        let expected = "custom fallback https://example.org:8443/path%20here"
        XCTAssertEqual(LibreCredentialDownload.diagnosticSource(url), expected)
        XCTAssertEqual(LibreCredentialDownload.storedSource("custom fallback " + url.absoluteString, gateways: []), expected)
        let gateway = try XCTUnwrap(URL(string: "https://example.org/public"))
        XCTAssertEqual(LibreCredentialDownload.storedSource("gateway 1", gateways: [gateway]), "gateway 1 https://example.org/public")
    }

    @MainActor
    func testBackupRestoresLibreGatewayURLsOnlyFromEncryptedArchivesWithConsent() async throws {
        let defaults = UserDefaults.standard
        let gen2Key = LibreCredentialFamily.libre2Gen2.fallbackURLKey
        let libre3Key = LibreCredentialFamily.libre3.fallbackURLKey
        let minuteKey = "libre2gen2.lastMinute.BACKUP-TEST"
        let markerKey = "libre3.identityInstallation"
        let keys = [gen2Key, libre3Key, minuteKey, markerKey]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }

        let sourceURL = "https://example.invalid/gen2?token=backup-test"
        let destinationURL = "https://example.invalid/current"
        defaults.set(sourceURL, forKey: gen2Key)
        defaults.set("https://example.invalid/libre3", forKey: libre3Key)
        defaults.set(150, forKey: minuteKey)
        defaults.set(true, forKey: markerKey)

        let core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let service = BackupService(coreDataManager: core)
        var options = BackupOptions(includesBgReadings: false, includesTreatments: false)
        let plain = try await service.createBackup(options: options)
        defer { try? FileManager.default.removeItem(at: plain.url.deletingLastPathComponent()) }
        let plainInspection = try service.inspectBackup(at: plain.url)
        for key in keys { XCTAssertNil(plainInspection.payload.settings?[key], key) }
        XCTAssertTrue(plainInspection.availableAccountCategories.isEmpty)

        options.includesAccounts = true
        options.passphrase = "archive-password"
        let encrypted = try await service.createBackup(options: options)
        defer { try? FileManager.default.removeItem(at: encrypted.url.deletingLastPathComponent()) }
        let inspected = try service.inspectBackup(at: encrypted.url, passphrase: options.passphrase)
        XCTAssertEqual(try inspected.payload.accounts?[gen2Key]?.decoded() as? String, sourceURL)
        XCTAssertEqual(try inspected.payload.accounts?[libre3Key]?.decoded() as? String, "https://example.invalid/libre3")
        for key in keys { XCTAssertNil(inspected.payload.settings?[key], key) }

        options.includesAccounts = false
        let protectedSettings = try await service.createBackup(options: options)
        defer { try? FileManager.default.removeItem(at: protectedSettings.url.deletingLastPathComponent()) }
        let legacySettings = try [gen2Key: BackupPropertyListValue(sourceURL)]
        for manifest in [plainInspection.payload.manifest, protectedSettings.manifest] {
            let payload = BackupPayload(manifest: manifest, settings: legacySettings, accounts: nil, alertTypes: nil,
                                        bgReadings: [], treatments: [], deviceStatuses: nil, profiles: nil)
            defaults.set(destinationURL, forKey: gen2Key)
            defaults.set(destinationURL, forKey: libre3Key)
            let legacyInspection = BackupInspection(payload: payload)
            XCTAssertEqual(legacyInspection.availableAccountCategories, manifest.isPasswordProtected ? [.libreCredentialGateways] : [])
            _ = try await service.restore(inspection: legacyInspection, mode: .ignore,
                                          restoresSettings: true, restoredAccountCategories: [.libreCredentialGateways])
            XCTAssertEqual(defaults.string(forKey: gen2Key), manifest.isPasswordProtected ? sourceURL : destinationURL)
            XCTAssertEqual(defaults.string(forKey: libre3Key), destinationURL, "A missing older setting leaves the current URL in place")
        }

        defaults.set(destinationURL, forKey: gen2Key)
        _ = try await service.restore(inspection: inspected, mode: .ignore, restoresSettings: false, restoredAccountCategories: [])
        XCTAssertEqual(defaults.string(forKey: gen2Key), destinationURL)
        let restored = try await service.restore(inspection: inspected, mode: .ignore, restoresSettings: false,
                                                 restoredAccountCategories: [.libreCredentialGateways])
        XCTAssertEqual(restored.accountStatuses[.libreCredentialGateways], .restored)
        XCTAssertEqual(defaults.string(forKey: gen2Key), sourceURL)
        XCTAssertEqual(defaults.string(forKey: libre3Key), "https://example.invalid/libre3")
    }

    @MainActor
    func testGen2BackupPreservesHistoricalSourceWithoutRestoringPeripheral() async throws {
        let source = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let context = source.mainManagedObjectContext
        let now = Date()
        let sensor = Sensor(startDate: now.addingTimeInterval(-3600), nsManagedObjectContext: context)
        sensor.sensorSerialNumber = "BACKUP-TEST"
        let device = Libre2(address: UUID().uuidString, name: "Gen 2 sensor", alias: nil,
                            nsManagedObjectContext: context, type: .Libre2Gen2Type)
        device.patchInfo = Self.patchInfo
        let reading = BgReading(timeStamp: now, sensor: sensor, calibration: nil, rawData: 130,
                                deviceName: CGMTransmitterType.Libre2Gen2.rawValue, nsManagedObjectContext: context)
        reading.calculatedValue = 130
        XCTAssertTrue(source.saveChangesSynchronously())

        let exporter = BackupService(coreDataManager: source)
        let archive = try await exporter.createBackup(options: BackupOptions(includesSettings: false, includesTreatments: false))
        defer { try? FileManager.default.removeItem(at: archive.url.deletingLastPathComponent()) }
        let inspection = try exporter.inspectBackup(at: archive.url)
        let destination = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        _ = try await BackupService(coreDataManager: destination).restore(
            inspection: inspection, mode: .keepCurrent, restoresSettings: false, restoredAccountCategories: []
        )
        let restored = try XCTUnwrap(destination.mainManagedObjectContext.fetch(BgReading.fetchRequest()).first)
        XCTAssertTrue(restored.isLibre2Gen2)
        XCTAssertEqual(restored.sensor?.sensorSerialNumber, sensor.sensorSerialNumber)
        XCTAssertNotNil(restored.sensor?.endDate)
        XCTAssertEqual(try destination.mainManagedObjectContext.count(for: BLEPeripheral.fetchRequest()), 0)
    }

    func testUsesUserEnteredFallbackCredentialURL() async throws {
        let suite = "test.libre2gen2.fallback." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let address = "https://vilenarios.com/N_77okRUfcI3lHxWJ0B3Zu1f5HMXTdIyl4TlvQ27xD8"
        defaults.set(address + "#private-fragment", forKey: LibreCredentialFamily.libre2Gen2.fallbackURLKey)

        do {
            let payload = try await LibreCredentialDownload.payload(from: [], family: .libre2Gen2, defaults: defaults) {
                _ = try Libre2Gen2RootKeys.validated($0)
                return $0
            }
            XCTAssertEqual(payload.source, "custom fallback " + address)
            let trace = try XCTUnwrap(Trace.getTraceFilesInData().0.first)
            let lines = String(decoding: trace, as: UTF8.self).split(separator: "\n").filter { $0.contains("Libre 2 Gen 2 credentials:") }
            XCTAssertTrue(lines.contains { $0.contains("custom fallback \(address) SHA-256 and payload validated") })
            XCTAssertFalse(lines.contains { $0.contains("private-fragment") })
            XCTAssertTrue(LibreCredentialDownload.matchesDigest(payload.data, Libre2Gen2CredentialStore.digest))
        } catch LibreCredentialDownload.DownloadError.unavailable {
            throw XCTSkip("The fallback endpoint could not be reached.")
        }
    }

    private static let uid = Data(hexadecimalString: "1122334455a407e0")!
    private static let patchInfo = Data([0x2C, 0x0A, 0x3A, 0x02, 0x81, 0x13])
    // LibreTransmitter Example2, also published in libre2sim's decryptFRAM vectors.
    private static let fram = Data(hexadecimalString:
        "815a101c030000000000000000000000000000000000000008da0213480500849600430500b896008305005c96008305005c96007505006496006d05005c960072050068d6007d05005c96007705005096006b05004096006105003896006905083696006505003496005105002496004b05003496004e0500509600c30700849600210800d4d500f10600d496006f0500ec9600890500149900950500c89800d505088698007106083298009b06008c5800d00600585800a80600249800b605002898001705000c9800f10400dc97005805003458009d05005897008f0500d496008a05008c96005805003496000e04089e5800c303000098007a0400189700f80400c89700420400409800150400649800710400fc97007104005097002f04083e58008604082a9800c10408c657009e06006097002c0700309700620c010071c63001ca091751140396805a00cda618a31a0000b2c860"
    )!

    func testLibre2PickerLabelAndGen2Policy() {
        XCTAssertEqual(BluetoothPeripheralType.Libre2Type.selectionTitle, "Libre 2/2 Plus")
        XCTAssertNil(BluetoothPeripheralType.Libre2Type.selectionSubtitle)
        XCTAssertEqual(BluetoothPeripheralType.preferredSelectionOrder[.CGM]?.filter {
            $0 == .Libre2Type || $0 == .Libre2Gen2Type
        }, [.Libre2Type])
        XCTAssertEqual(BluetoothPeripheralType.Libre2Gen2Type.category(), .CGM)
        XCTAssertTrue(BluetoothPeripheralType.Libre2Gen2Type.needsNFCScanToConnect())
        XCTAssertFalse(BluetoothPeripheralType.Libre2Gen2Type.canWebOOP())
        XCTAssertEqual(CGMTransmitterType.Libre2Gen2.osAidSharingPolicy, .blocked)
    }

    func testPatchInfoRoutesBothGenerationsAndKeepsUnknownMarketsGeneric() throws {
        let fixtures: [(String, Int, String, UInt8)] = [
            ("9D0830010000", 1, "Libre 2", 0x01),
            ("C50930010000", 1, "Libre 2", 0x01),
            ("C60931010000", 1, "Libre 2 Plus", 0x01),
            ("7F0E30010000", 1, "Libre 2", 0x01),
            ("7F0E31010000", 1, "Libre 2 Plus", 0x01),
            ("840E3101CD02", 1, "Libre 2 Plus", 0x01),
            ("AA0A30010001", 1, "Libre 2/2 Plus", 0x01),
            ("2B0A3902BEAD", 2, "Libre 2", 0x02),
            ("7F0E3A040000", 2, "Libre 2/2 Plus", 0x04),
            ("2C0A3A028113", 2, "Libre 2 Plus", 0x02),
            ("2B0A3A081FE1", 2, "Libre 2 Plus", 0x08),
            ("2B0A390800000001", 2, "Libre 2", 0x08),
            ("2B0A3A040000", 2, "Libre 2/2 Plus", 0x04),
            ("2B0A3A000000", 2, "Libre 2/2 Plus", 0x00)
        ]
        for (hex, generation, model, region) in fixtures {
            let patchInfo = try XCTUnwrap(Data(hexadecimalString: hex))
            let detected = try XCTUnwrap(Libre2SensorIdentification(patchInfo: patchInfo), hex)
            XCTAssertEqual(detected.generation, generation, hex)
            XCTAssertEqual(detected.modelName, model, hex)
            XCTAssertEqual(detected.regionCode, region, hex)
            XCTAssertEqual(Libre2Gen2Pairing.supports(patchInfo), generation == 2, hex)
            XCTAssertEqual(detected.serialNumber(uid: Self.uid),
                           LibreSensorSerialNumber(withUID: Self.uid, with: .libre2)?.serialNumber, hex)
        }
        for hex in ["2C0A3A02", "760A74020001", "2B0A4A020001"] {
            XCTAssertNil(Libre2SensorIdentification(patchInfo: try XCTUnwrap(Data(hexadecimalString: hex))), hex)
        }
        let unfamiliarBatch = try XCTUnwrap(Libre2SensorIdentification(patchInfo: Data([0xAA, 0x0A, 0x30, 0x01, 0, 1])))
        XCTAssertTrue(unfamiliarBatch.needsFullLegacyCRC)
        XCTAssertFalse(unfamiliarBatch.supportsGen1Activation)
        let latinAmerican = try XCTUnwrap(Libre2SensorIdentification(patchInfo: Data([0x2B, 0x0A, 0x3A, 0x08, 0x1F, 0xE1])))
        let otherMarket = try XCTUnwrap(Libre2SensorIdentification(patchInfo: Data([0x2B, 0x0A, 0x3B, 0x08, 0x1F, 0xE1])))
        XCTAssertNotNil(latinAmerican.marketHint)
        XCTAssertNil(otherMarket.marketHint)
        XCTAssertEqual(latinAmerican.diagnosticType, "Libre 2 Plus Gen 2")
        XCTAssertTrue(latinAmerican.logDescription.contains("security version 10, region 0x08"))
        XCTAssertTrue(latinAmerican.logDescription.contains("patch prefix 2B0A3A08"))
        XCTAssertFalse(latinAmerican.logDescription.contains("1FE1"))
    }

    func testExistingLibre2DevicesCanMigrateToModelWithOptionalPatchMetadata() throws {
        let folder = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let oldModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: folder.appendingPathComponent("xdrip v39.mom")))
        let gen2Model = try XCTUnwrap(NSManagedObjectModel(contentsOf: folder.appendingPathComponent("xdrip v40.mom")))
        let currentModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: folder))
        XCTAssertNoThrow(try NSMappingModel.inferredMappingModel(forSourceModel: oldModel, destinationModel: currentModel))
        XCTAssertNoThrow(try NSMappingModel.inferredMappingModel(forSourceModel: gen2Model, destinationModel: currentModel))
        XCTAssertNil(oldModel.entitiesByName["Libre2"]?.attributesByName["usesGen2"])
        XCTAssertEqual(currentModel.entitiesByName["Libre2"]?.attributesByName["usesGen2"]?.defaultValue as? Bool, false)
        XCTAssertTrue(currentModel.entitiesByName["Libre2"]?.attributesByName["patchInfo"]?.isOptional == true)

        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: currentModel)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        context.persistentStoreCoordinator = coordinator
        let legacy = Libre2(address: UUID().uuidString, name: "EU sensor", alias: nil, nsManagedObjectContext: context)
        let gen2 = Libre2(address: UUID().uuidString, name: "Gen 2 sensor", alias: nil, nsManagedObjectContext: context, type: .Libre2Gen2Type)
        XCTAssertEqual(legacy.bluetoothPeripheralType(), .Libre2Type)
        XCTAssertEqual(gen2.bluetoothPeripheralType(), .Libre2Gen2Type)
        XCTAssertNil(legacy.detectedSensor)
        XCTAssertNil(gen2.detectedSensor)
        legacy.patchInfo = Self.patchInfo
        gen2.patchInfo = Self.patchInfo
        XCTAssertNil(legacy.detectedSensor)
        XCTAssertEqual(gen2.detectedSensor?.modelName, "Libre 2 Plus")
    }

    func testMigratesDevelopAndTestFlightSQLiteStores() throws {
        let models = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let current = try XCTUnwrap(NSManagedObjectModel(contentsOf: models))

        for version in [41, 45] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("Libre.sqlite")
            let previous = try XCTUnwrap(NSManagedObjectModel(contentsOf: models.appendingPathComponent("xdrip v\(version).mom")))
            let writer = NSPersistentStoreCoordinator(managedObjectModel: previous)
            let originalStore = try writer.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
            let oldContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
            oldContext.persistentStoreCoordinator = writer
            let sensor = NSEntityDescription.insertNewObject(forEntityName: "Libre2", into: oldContext)
            let peripheral = NSEntityDescription.insertNewObject(forEntityName: "BLEPeripheral", into: oldContext)
            peripheral.setValue(UUID().uuidString, forKey: "address")
            peripheral.setValue("Libre 2", forKey: "name")
            peripheral.setValue("saved sensor serial", forKey: "sensorSerialNumber")
            peripheral.setValue(true, forKey: "shouldconnect")
            peripheral.setValue(true, forKey: "webOOPEnabled")
            peripheral.setValue(false, forKey: "parameterUpdateNeededAtNextConnect")
            sensor.setValue(peripheral, forKey: "blePeripheral")
            if version == 41 {
                sensor.setValue(true, forKey: "usesGen2")
                sensor.setValue(Self.patchInfo, forKey: "patchInfo")
            }
            try oldContext.save()
            oldContext.reset()
            try writer.remove(originalStore)

            let reader = NSPersistentStoreCoordinator(managedObjectModel: current)
            try reader.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url, options: [
                NSMigratePersistentStoresAutomaticallyOption: true,
                NSInferMappingModelAutomaticallyOption: true
            ])
            let newContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
            newContext.persistentStoreCoordinator = reader
            let migrated = try XCTUnwrap(newContext.fetch(NSFetchRequest<Libre2>(entityName: "Libre2")).first)
            XCTAssertEqual(migrated.usesGen2, version == 41)
            XCTAssertEqual(migrated.patchInfo, version == 41 ? Self.patchInfo : nil)
            XCTAssertEqual(migrated.blePeripheral.sensorSerialNumber, "saved sensor serial")
            XCTAssertTrue(migrated.blePeripheral.shouldconnect)
        }
    }

    func testGen2SessionKeepsItsStartDateWhenTheSameSerialResumes() throws {
        let modelURL = try XCTUnwrap(Bundle.main.url(forResource: "xdrip", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let sensor = Sensor(startDate: start, nsManagedObjectContext: context)
        let serial = "saved Libre 2 serial"

        XCTAssertFalse(sensor.bindLibre2Gen2Session(serialNumber: serial, adoptUnidentifiedSession: false))
        XCTAssertTrue(sensor.bindLibre2Gen2Session(serialNumber: serial, adoptUnidentifiedSession: true))
        try context.save()
        context.reset()

        let restored = try XCTUnwrap(context.fetch(Sensor.fetchRequest()).first)
        XCTAssertTrue(restored.bindLibre2Gen2Session(serialNumber: serial, adoptUnidentifiedSession: false))
        XCTAssertFalse(restored.bindLibre2Gen2Session(serialNumber: "different serial", adoptUnidentifiedSession: true))
        XCTAssertEqual(restored.sensorSerialNumber, serial)
        XCTAssertEqual(restored.startDate, start)
        XCTAssertNil(restored.endDate)
    }

    func testAuthenticatedNFCScanAndReceiverTakeover() async throws {
        for slot in [1, 2] {
            let tag = try Tag(slot: slot, fram: Self.fram)
            let pairing = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots, send: tag.send)
            XCTAssertEqual(pairing.rootSlot, slot)
            XCTAssertEqual(pairing.wearMinutes, 20759)
            XCTAssertEqual(pairing.calibration.i2, LibreCalibrationInfo(bytes: Self.fram, libreSensorType: .libre2).i2)
            XCTAssertEqual(pairing.provisioning, Data(tag.prefix + tag.salt + [10, 11, 12]))
            XCTAssertTrue(pairing.matchesAdvertisement("665544332211"))
            XCTAssertTrue(pairing.matchesAdvertisement("abbott" + pairing.serial))
            XCTAssertFalse(pairing.matchesAdvertisement("ABBOTT00000000000"))
            XCTAssertEqual(tag.readCount, 15)
            XCTAssertTrue(tag.streamingEnabled)
        }
    }

    func testFreshGen2SensorActivatesOnceAndEnablesStreamingDuringWarmup() async throws {
        let tag = try Tag(slot: 1, fram: Self.freshFRAM())
        var confirmed = false
        let activation = Libre2NFCActivation(resuming: false, willSend: {}, didConfirm: { confirmed = true })
        _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                           activation: activation, send: tag.send)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(tag.activationWrites, 1)
        XCTAssertTrue(tag.streamingEnabled)
        XCTAssertEqual(tag.readCount, 17)
    }

    func testMissingActivationReplyChecksStateBeforeEnablingStreaming() async throws {
        let tag = try Tag(slot: 1, fram: Self.freshFRAM())
        tag.loseActivationReply = true
        let activation = Libre2NFCActivation(resuming: false, willSend: {}, didConfirm: {})
        _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                           activation: activation, send: tag.send)
        XCTAssertEqual(tag.activationWrites, 1)
        XCTAssertTrue(tag.streamingEnabled)
        let activationIndex = try XCTUnwrap(tag.commands.firstIndex(of: Libre2Gen2.cmdActivate))
        let streamingIndex = try XCTUnwrap(tag.commands.firstIndex(of: Libre2Gen2.cmdEnableStreaming))
        XCTAssertTrue(tag.commands[activationIndex..<streamingIndex].contains(Libre2Gen2.cmdReadBlocks))
    }

    func testUnconfirmedActivationDoesNotResendWithinTheScan() async throws {
        let tag = try Tag(slot: 1, fram: Self.freshFRAM())
        tag.loseActivationReply = true
        tag.appliesActivation = false
        let activation = Libre2NFCActivation(resuming: false, willSend: {}, didConfirm: {})
        do {
            _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                               activation: activation, send: tag.send)
            XCTFail("Expected an unconfirmed start")
        } catch Libre2NFCActivationError.unconfirmed {
            XCTAssertEqual(tag.activationWrites, 1)
            XCTAssertEqual(tag.readCount, 2)
            XCTAssertFalse(tag.streamingEnabled)
        }

        tag.appliesActivation = true
        let previousCommandCount = tag.commands.count
        let resumed = Libre2NFCActivation(resuming: true, willSend: {}, didConfirm: {})
        _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                           activation: resumed, send: tag.send)
        let retry = Array(tag.commands.dropFirst(previousCommandCount))
        let activationIndex = try XCTUnwrap(retry.firstIndex(of: Libre2Gen2.cmdActivate))
        XCTAssertTrue(retry[..<activationIndex].contains(Libre2Gen2.cmdReadBlocks))
        XCTAssertEqual(tag.activationWrites, 2)
        XCTAssertTrue(tag.streamingEnabled)
    }

    func testAlreadyStartedGen2SensorResumesOnlyAnEarlierStartAttempt() async throws {
        let tag = try Tag(slot: 1, fram: Self.fram)
        let activation = Libre2NFCActivation(resuming: false, willSend: {}, didConfirm: {})
        do {
            _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                               activation: activation, send: tag.send)
            XCTFail("Expected an already-started sensor to use Connect")
        } catch Libre2NFCActivationError.alreadyStarted {
            XCTAssertEqual(tag.activationWrites, 0)
            XCTAssertFalse(tag.streamingEnabled)
        }
        let resumed = Libre2NFCActivation(resuming: true, willSend: {}, didConfirm: {})
        _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                           activation: resumed, send: tag.send)
        XCTAssertEqual(tag.activationWrites, 0)
        XCTAssertTrue(tag.streamingEnabled)
    }

    func testInvalidFreshHeaderPreventsActivation() async throws {
        var fram = Self.freshFRAM()
        fram[0] ^= 1
        let tag = try Tag(slot: 1, fram: fram)
        let activation = Libre2NFCActivation(resuming: false, willSend: {}, didConfirm: {})
        do {
            _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots,
                                               activation: activation, send: tag.send)
            XCTFail("Expected a sensor with a corrupt header to be rejected")
        } catch Libre2Gen2PairingError.invalidMemory {
            XCTAssertEqual(tag.activationWrites, 0)
            XCTAssertFalse(tag.streamingEnabled)
        }
    }

    private static func freshFRAM() -> Data {
        var fresh = fram
        fresh[4] = 0x01
        let checksum = Tag.addCRC(Array(fresh[2..<24])).suffix(2)
        fresh.replaceSubrange(0..<2, with: checksum)
        return fresh
    }

    func testWrongOrCorruptSensorDoesNotChangeItsReceiver() async throws {
        let tag = try Tag(slot: 1, fram: Self.fram)
        do {
            _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: "another sensor", roots: Self.roots, send: tag.send)
            XCTFail("Expected the previously selected serial to be enforced")
        } catch Libre2Gen2PairingError.wrongSensor {
            XCTAssertEqual(tag.readCount, 0)
        }
        var invalidFRAM = Self.fram
        invalidFRAM[30] ^= 1
        let corrupt = try Tag(slot: 1, fram: invalidFRAM)
        do {
            _ = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots, send: corrupt.send)
            XCTFail("Expected the invalid FRAM to be rejected")
        } catch Libre2Gen2PairingError.invalidMemory {
            XCTAssertFalse(corrupt.streamingEnabled)
        }
    }

    func testReconnectValidatesFragmentsAndCRCBeforeDeliveringGlucose() async throws {
        let tag = try Tag(slot: 1, fram: Self.fram)
        let pairing = try await Libre2Gen2Pairing.pair(uid: Self.uid, patchInfo: Self.patchInfo, expectedSerial: nil, roots: Self.roots, send: tag.send)
        let first = try Libre2Gen2Connection(pairing: pairing, credential: tag.credential)
        let firstKey = try open(first, tag: tag, challengeCounter: 1, context: Array(repeating: 0x44, count: 16))
        let payload = payload(age: 3170)
        let oldPacket = try tag.frame(payload, key: firstKey)
        XCTAssertEqual(try receive(oldPacket, with: first), payload)

        let second = try Libre2Gen2Connection(pairing: pairing, credential: tag.credential)
        XCTAssertNil(try receive(oldPacket, with: second))
        let secondKey = try open(second, tag: tag, challengeCounter: 4, context: Array(repeating: 0x55, count: 16))
        XCTAssertThrowsError(try receive(oldPacket, with: second))
        var damaged = try tag.frame(payload, key: secondKey)
        damaged[15] ^= 1
        XCTAssertThrowsError(try receive(damaged, with: second))
        XCTAssertEqual(try receive(tag.frame(payload, key: secondKey), with: second), payload)

        let now = ContinuousClock().now
        let packet = try tag.frame(payload, key: secondKey)
        XCTAssertNil(try second.receiveGlucose(packet.prefix(20), at: now))
        XCTAssertNil(try second.receiveGlucose(Data(packet[20..<38]), at: now.advanced(by: .seconds(3))))
        XCTAssertNil(try second.receiveGlucose(packet.suffix(8), at: now.advanced(by: .seconds(3))))
        XCTAssertEqual(try receive(packet, with: second), payload)
    }

    func testCalibratedReadingAndSparseBackfillRespectSensorMinutes() throws {
        let calibration = LibreCalibrationInfo(bytes: Self.fram, libreSensorType: .libre2)
        let frame = try XCTUnwrap(Libre2Gen2GlucoseFrame(data: payload(age: 3170)))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = frame.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: nil)
        XCTAssertEqual(first.count, 1)
        let live = try XCTUnwrap(first.first)
        XCTAssertEqual(live.timeStamp, date)
        XCTAssertTrue((40...500).contains(live.glucoseLevelRaw))
        let recovered = frame.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: 3120)
        XCTAssertEqual(recovered.map { Int(date.timeIntervalSince($0.timeStamp) / 60) }, [0, 5, 12, 20, 35])
        XCTAssertTrue(recovered.dropFirst().allSatisfy { $0.isHistoricalCollection })
        XCTAssertTrue(frame.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: 3170).isEmpty)
        XCTAssertTrue(frame.readings(calibration: calibration, wearMinutes: 3169, receivedAt: date, lastMinute: nil).isEmpty)
        let warmingUp = try XCTUnwrap(Libre2Gen2GlucoseFrame(data: payload(age: 59)))
        XCTAssertTrue(warmingUp.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: nil).isEmpty)
        let warmedUp = try XCTUnwrap(Libre2Gen2GlucoseFrame(data: payload(age: 60)))
        XCTAssertEqual(warmedUp.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: nil).count, 1)
    }

    func testInvalidStoredValuesAndSlicedPayload() throws {
        XCTAssertNil(Self.roots.credential(rootSlot: .min))
        var calibration = LibreCalibrationInfo(bytes: Self.fram, libreSensorType: .libre2)
        let prefixed = Data([0]) + payload(age: 3170)
        let frame = try XCTUnwrap(Libre2Gen2GlucoseFrame(data: prefixed.dropFirst()))
        let date = Date()
        XCTAssertEqual(frame.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: .min).count, 1)

        calibration.i2 = .min
        XCTAssertTrue(frame.readings(calibration: calibration, wearMinutes: 20759, receivedAt: date, lastMinute: nil).isEmpty)
    }

    private func payload(age: Int) -> Data {
        let raw = LibreCalibrationInfo.readBits(Self.fram, 28, 0, 14)
        let temperature = LibreCalibrationInfo.readBits(Self.fram, 28, 24, 14)
        var bytes = Data(repeating: 0, count: 42)
        for index in 0..<10 {
            bytes = LibreCalibrationInfo.writeBits(bytes, index * 4, 0, 14, raw)
            bytes = LibreCalibrationInfo.writeBits(bytes, index * 4, 14, 12, temperature >> 2)
        }
        bytes[40] = UInt8(truncatingIfNeeded: age)
        bytes[41] = UInt8(age >> 8)
        return Data(Tag.addCRC(Array(bytes)))
    }

    private func open(_ connection: Libre2Gen2Connection, tag: Tag, challengeCounter: UInt8, context: [UInt8]) throws -> [UInt8] {
        XCTAssertEqual(connection.didSubscribeToAuthentication(), Data([0x20]))
        let challenge = Data(tag.tagRandom + [challengeCounter, 0, 0, 0, 0, 0, 0])
        guard case .write(let request) = try connection.receiveAuthentication(challenge) else {
            throw TestError.unexpectedCommand
        }
        let counter = UInt32(challengeCounter)
        let requestIV = try Libre2Gen2.authNonce(seed: tag.salt, counter: counter)
        let plain = try Libre2Gen2.speckCTR(key: tag.sensorKey, iv: requestIV, data: Array(request.dropFirst()))
        let replyIV = try Libre2Gen2.authNonce(seed: tag.salt, counter: counter + 1)
        let reply = try Libre2Gen2.speckCTR(key: tag.sensorKey, iv: replyIV, data: Array(plain.prefix(7)) + context) + [0, 0]
        XCTAssertNil(try connection.receiveAuthentication(Data(reply.prefix(7))))
        guard case .subscribeToGlucose = try connection.receiveAuthentication(Data(reply.suffix(18))) else {
            throw TestError.unexpectedCommand
        }
        return try tag.credential.sessionKey(context: context)
    }

    private func receive(_ packet: Data, with connection: Libre2Gen2Connection) throws -> Data? {
        let now = ContinuousClock().now
        XCTAssertNil(try connection.receiveGlucose(packet.prefix(20), at: now))
        XCTAssertNil(try connection.receiveGlucose(Data(packet[20..<38]), at: now))
        guard case .glucose(let payload) = try connection.receiveGlucose(packet.suffix(8), at: now) else { return nil }
        return payload
    }

    private enum TestError: Error { case unexpectedCommand }

    private final class Tag {
        let slot: Int
        private(set) var fram: Data
        var loseActivationReply = false
        var appliesActivation = true
        private(set) var activationWrites = 0
        private(set) var commands = [UInt8]()
        let credential: Libre2Gen2Credential
        let sensorKey: [UInt8]
        let tagRandom: [UInt8] = [1, 2, 3, 4, 5, 6, 7]
        let salt: [UInt8] = [0x80, 2, 3]
        let prefix: [UInt8] = [0x90, 2, 3, 4]
        private let epoch: [UInt8] = [5, 6]
        private let context = [UInt8](repeating: 0x12, count: 16)
        private var counter: UInt32 = 0
        private var dataKey: [UInt8]?
        private(set) var readCount = 0
        private(set) var streamingEnabled = false

        init(slot: Int, fram: Data) throws {
            self.slot = slot
            self.fram = fram
            credential = try XCTUnwrap(Libre2Gen2Tests.roots.credential(rootSlot: slot))
            sensorKey = try credential.kauth(uid: Array(Libre2Gen2Tests.uid))
        }

        func send(_ parameters: Data) async throws -> Data {
            let bytes = Array(parameters)
            guard let command = bytes.first else { throw TestError.unexpectedCommand }
            commands.append(command)
            switch command {
            case 0x22:
                return Data([0, 0, UInt8(slot), 0])
            case 0x20:
                counter += 1
                let challenge = tagRandom + [UInt8(counter), 0, 0, 0, 0, 0, 0] + salt + prefix + epoch
                return Data(Self.addCRC(challenge))
            case 0x1F, 0x1E, 0x1B:
                let iv = Libre2Gen2.nfcAuthNonce(salt: salt, counter: counter)
                let plain = try Libre2Gen2.speckCTR(key: sensorKey, iv: iv, data: Array(bytes.dropFirst()))
                guard plain.count == 15, plain[7] == ~bytes[0], Array(plain.suffix(7)) == tagRandom else {
                    throw TestError.unexpectedCommand
                }
                let host = Array(plain.prefix(7))
                let response: [UInt8]
                if bytes[0] == 0x1F {
                    dataKey = try credential.sessionKey(context: context)
                    response = host + context
                } else if bytes[0] == 0x1B {
                    activationWrites += 1
                    if appliesActivation {
                        fram[4] = 0x02
                        let checksum = Self.addCRC(Array(fram[2..<24])).suffix(2)
                        fram.replaceSubrange(0..<2, with: checksum)
                    }
                    if loseActivationReply { throw TestError.unexpectedCommand }
                    response = tagRandom + [1, 2, 3, 4, 5] + host
                } else {
                    streamingEnabled = true
                    response = tagRandom + [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 10, 11, 12] + host
                }
                let replyIV = Libre2Gen2.nfcAuthNonce(salt: salt, counter: counter + 1)
                let reply = try Libre2Gen2.speckCTR(key: sensorKey, iv: replyIV, data: response)
                return Data(Array(repeating: 0, count: 8) + Self.addCRC(reply))
            case 0x21:
                let key = try XCTUnwrap(dataKey)
                let start = Int(bytes[1])
                let count = Int(bytes[2]) + 1
                var reply = [UInt8](repeating: 0, count: 8)
                for block in start..<(start + count) {
                    let iv = [0, UInt8(block)] + prefix + epoch
                    reply += try Libre2Gen2.speckCTR(key: key, iv: iv, data: Array(fram[(block * 8)..<(block * 8 + 8)]))
                }
                readCount += 1
                return Data(reply)
            default:
                throw TestError.unexpectedCommand
            }
        }

        func frame(_ payload: Data, key: [UInt8]) throws -> Data {
            let sequence: [UInt8] = [0x34, 0x12]
            let iv = try Libre2Gen2.dataIV(streamID: prefix, packetCounter: sequence)
            return Data(sequence + (try Libre2Gen2.speckCTR(key: key, iv: iv, data: Array(payload))))
        }

        static func addCRC(_ bytes: [UInt8]) -> [UInt8] {
            let crc = Libre2Gen2.crc16(bytes)
            return bytes + [UInt8(truncatingIfNeeded: crc), UInt8(crc >> 8)]
        }
    }
}
