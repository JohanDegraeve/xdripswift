//
//  BackupService.swift
//  xdrip
//
//  Created by Paul Plant on 13/7/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CoreData
import Foundation
import os

// Creates and restores self-contained archives without carrying live sensor or connection state.
final class BackupService: @unchecked Sendable {
    private static let magic = Data("XDRIPBKP1".utf8)
    private static let accountKeys = BackupAccountCategory.allKeys
    // Runtime, sensor-specific and current post-processing values must not move between app instances.
    private static let excludedSettingKeys: Set<String> = [
        UserDefaults.Key.dexcomSensorSessionIdentityData.rawValue,
        UserDefaults.Key.nightscoutFollowerGapFillLastAuditEndDate.rawValue,
        UserDefaults.Key.nightscoutFollowerGapFillSite.rawValue,
        UserDefaults.Key.nightscoutFollowerGapFillCoverage.rawValue,
        UserDefaults.Key.careLinkTimestampRepairCompleted.rawValue,
        UserDefaults.Key.careLinkHistoryRestoreGeneration.rawValue,
        UserDefaults.Key.careLinkPatientAliases.rawValue,
        UserDefaults.Key.careLinkDeviceOffsets.rawValue,
        "pendingHealthKitReplacements",
        // Ignore retired OS-AID delay settings stored on older installations.
        "loopDelaySchedule", "loopDelayValueInMinutes", "timeStampLatestLoopSharedBgReading",
        "healthKitSyncVersion",
        "is15DayDexcomG7",
        // Exclude retired NovoPen enablement and purge shot preferences by their original stored keys.
        "novoPenEnabled", "novoPenIgnoreAirShots", "novoPenAirShotMaxUnits", "novoPenAirShotWindowMinutes",
        NovoPenScanHistory.storageKey,
        // Keep removed credentials out of settings backups from upgraded installations.
        "m5StackWiFiName1", "m5StackWiFiName2", "m5StackWiFiName3",
        "m5StackWiFiPassword1", "m5StackWiFiPassword2", "m5StackWiFiPassword3",
        UserDefaults.Key.timeStampOfLastFollowerConnection.rawValue,
        UserDefaults.Key.medtrumEasyViewCachedConnections.rawValue,
        UserDefaults.Key.medtrumEasyViewConnectionsFetchFailed.rawValue,
        UserDefaults.Key.medtrumEasyViewPreventLogin.rawValue,
        UserDefaults.Key.medtrumEasyViewUserType.rawValue,
        UserDefaults.Key.libreLinkUpPreventLogin.rawValue,
        UserDefaults.Key.libreLinkUpCountry.rawValue,
        UserDefaults.Key.libreLinkUpVersion.rawValue,
        UserDefaults.Key.careLinkVersion.rawValue,
        UserDefaults.Key.libreLinkUpReAcceptNeeded.rawValue,
        UserDefaults.Key.libreLinkUpIs15DaySensor.rawValue,
        UserDefaults.Key.snoozeAllAlertsFromDate.rawValue,
        UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue,
        UserDefaults.Key.enableAdjustment.rawValue,
        UserDefaults.Key.enableSmoothing.rawValue,
        UserDefaults.Key.enableLatestReadingSmoothing.rawValue,
        UserDefaults.Key.latestReadingSmoothingStrength.rawValue,
        UserDefaults.Key.loopShareSmoothedLatestReading.rawValue,
        UserDefaults.Key.loopShareLiveReadings.rawValue,
        LatestReadingSmoothing.stateKey,
        NightscoutSyncManager.historicalBgQueueKey,
        UserDefaults.Key.bgAdjustmentEditingPreferences.rawValue,
        UserDefaults.Key.bgSmoothingPeriodInMinutes.rawValue,
        UserDefaults.Key.bgSmoothingStrength.rawValue,
        UserDefaults.Key.bgSmoothingAlgorithm.rawValue,
        UserDefaults.Key.useFiveMinuteReadings.rawValue,
        UserDefaults.Key.fiveMinuteReadingsStartTimeStamp.rawValue,
        UserDefaults.Key.postProcessingStartTimeStamp.rawValue,
        UserDefaults.Key.postProcessingApplyFromTimeStamp.rawValue,
        UserDefaults.Key.postProcessingSourceContextIdentifier.rawValue,
        UserDefaults.Key.postProcessingPreviewChartHoursToShow.rawValue,
        UserDefaults.Key.activeSensorSerialNumber.rawValue,
        UserDefaults.Key.activeSensorTransmitterId.rawValue,
        UserDefaults.Key.activeSensorDescription.rawValue,
        UserDefaults.Key.activeSensorStartDate.rawValue,
        UserDefaults.Key.activeSensorMaxSensorAgeInDays.rawValue,
        UserDefaults.Key.activeSensorMaxSensorAgeInDaysOverridenAnubis.rawValue,
        UserDefaults.Key.nightscoutSyncRequired.rawValue,
        UserDefaults.Key.nightscoutTreatmentsUpdateCounter.rawValue,
        UserDefaults.Key.nightscoutDeviceStatus.rawValue,
        UserDefaults.Key.nightscoutDeviceStatusWasUpdated.rawValue,
        UserDefaults.Key.nightscoutProfile.rawValue,
        UserDefaults.Key.storeReadingsInHealthkitAuthorized.rawValue,
        UserDefaults.Key.timeStampLatestHealthKitStoreBgReading.rawValue,
        UserDefaults.Key.dexcomShareLoginFailedTimestamp.rawValue,
        UserDefaults.Key.missedReadingAlertChanged.rawValue,
        UserDefaults.Key.timeStampAppLaunch.rawValue,
        UserDefaults.Key.timeStampLatestNSUploadedBgReadingToNightscout.rawValue,
        UserDefaults.Key.timeStampLatestNightscoutSyncRequest.rawValue,
        UserDefaults.Key.timeStampLatestNSUploadedCalibrationToNightscout.rawValue,
        UserDefaults.Key.timeStampLatestDexcomShareUploadedBgReading.rawValue,
        UserDefaults.Key.transmitterBatteryInfo.rawValue,
        UserDefaults.Key.timeStampOfLastBatteryReading.rawValue,
        UserDefaults.Key.readingsStoredInSharedUserDefaultsAsDictionary.rawValue,
        UserDefaults.Key.nfcScanFailed.rawValue,
        UserDefaults.Key.nfcScanSuccessful.rawValue,
        UserDefaults.Key.stopActiveSensor.rawValue,
        UserDefaults.Key.libre1DerivedAlgorithmParameters.rawValue,
        UserDefaults.Key.previousRawLibreValues.rawValue,
        UserDefaults.Key.previousRawGlucoseValues.rawValue,
        UserDefaults.Key.previousRawTemperatureValues.rawValue,
        UserDefaults.Key.previousTemperatureAdjustmentValues.rawValue,
        UserDefaults.Key.cgmTransmitterDeviceAddress.rawValue,
        UserDefaults.Key.appInForeGround.rawValue,
        UserDefaults.Key.libreActiveSensorUnlockCode.rawValue,
        UserDefaults.Key.libreActiveSensorUnlockCount.rawValue,
        UserDefaults.Key.libreSensorUID.rawValue,
        UserDefaults.Key.librePatchInfo.rawValue,
        UserDefaults.Key.timeStampOfLastHeartBeat.rawValue,
        UserDefaults.Key.updateSnoozeStatus.rawValue,
        UserDefaults.Key.calenderId.rawValue,
        UserDefaults.Key.lastHousekeepingDate.rawValue,
        UserDefaults.Key.lastHousekeepingAttemptDate.rawValue,
        UserDefaults.Key.lastHousekeepingAttemptRetentionPeriodInDays.rawValue,
        UserDefaults.Key.lastHousekeepingRetentionPeriodInDays.rawValue,
        UserDefaults.Key.lastHousekeepingBgReadingsDeleted.rawValue,
        UserDefaults.Key.lastHousekeepingTreatmentsDeleted.rawValue,
        UserDefaults.Key.lastHousekeepingCalibrationsDeleted.rawValue,
    ]

    private let coreDataManager: CoreDataManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryDataManagement)

    init(coreDataManager: CoreDataManager) {
        self.coreDataManager = coreDataManager
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
    }

    // MARK: - Incoming Documents

    /// Copies a document opened by iOS into this app instance before the source access expires.
    static func copyIncomingBackup(from sourceURL: URL) throws -> URL {
        guard sourceURL.pathExtension.lowercased() == "xdripbackup" else {
            throw BackupError.invalidFile
        }

        let accessedSecurityScopedResource = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessedSecurityScopedResource {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fileManager = FileManager.default
        let cachesURL = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let requestDirectory = cachesURL
            .appendingPathComponent("Incoming Backups", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: requestDirectory, withIntermediateDirectories: true)
        let destinationURL = requestDirectory.appendingPathComponent(sourceURL.lastPathComponent)

        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(
            readingItemAt: sourceURL,
            options: [],
            error: &coordinationError
        ) { coordinatedURL in
            do {
                try fileManager.copyItem(at: coordinatedURL, to: destinationURL)
            } catch {
                copyError = error
            }
        }

        if let error = copyError ?? coordinationError {
            try? fileManager.removeItem(at: requestDirectory)
            throw error
        }

        return destinationURL
    }

    // MARK: - Archive Creation and Inspection

    func createBackup(options: BackupOptions) async throws -> CreatedBackup {
        let startedAt = Date()
        trace(
            "in createBackup, starting. encrypted = %{public}@, settings = %{public}@, accounts = %{public}@, BG readings = %{public}@, treatments = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            (options.passphrase?.isEmpty == false).description,
            options.includesSettings.description,
            options.includesAccounts.description,
            options.includesBgReadings.description,
            options.includesTreatments.description
        )
        let settings = options.includesSettings ? try storedSettings() : nil
        guard !options.includesAccounts || options.passphrase?.isEmpty == false else {
            throw BackupError.missingPassphrase
        }
        let storedAccounts = options.includesAccounts ? try storedValues(including: Self.accountKeys) : nil
        let accounts = storedAccounts?.isEmpty == false ? storedAccounts : nil

        let context = coreDataManager.privateChildManagedObjectContext()
        let includesLoopData = options.includesBgReadings || options.includesTreatments
        let snapshot = try await context.perform {
            let alertTypes = options.includesSettings ? try self.exportAlertTypes(context: context) : []
            let bgReadings = options.includesBgReadings ? try self.exportBgReadings(context: context) : []
            let treatments = options.includesTreatments ? try self.exportTreatments(context: context) : []
            let deviceStatuses = includesLoopData ? try self.exportDeviceStatuses(context: context) : []
            let profiles = includesLoopData ? try self.exportProfiles(context: context) : []
            // Battery history travels with glucose history, without restoring device connections.
            let batteryHistory = options.includesBgReadings ? try self.exportBatteryHistory(context: context) : []
            return (alertTypes, bgReadings, treatments, deviceStatuses, profiles, batteryHistory)
        }

        let info = Bundle.main.infoDictionary
        let manifest = BackupManifest(
            format: "xdrip-backup",
            formatVersion: BackupManifest.currentFormatVersion,
            createdAt: Date(),
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: info?["CFBundleVersion"] as? String ?? "unknown",
            bgReadingCount: snapshot.1.count,
            treatmentCount: snapshot.2.count,
            deviceStatusCount: snapshot.3.count,
            profileCount: snapshot.4.count,
            firstBgReadingDate: snapshot.1.map(\.timeStamp).min(),
            lastBgReadingDate: snapshot.1.map(\.timeStamp).max(),
            firstTreatmentDate: snapshot.2.map(\.date).min(),
            firstDeviceStatusDate: snapshot.3.map(\.createdAt).min(),
            firstProfileDate: snapshot.4.map(\.startDate).min(),
            includesSettings: options.includesSettings,
            includesAccounts: accounts?.isEmpty == false,
            isPasswordProtected: options.passphrase?.isEmpty == false
        )
        let payload = BackupPayload(
            manifest: manifest,
            settings: settings,
            accounts: accounts,
            alertTypes: snapshot.0,
            bgReadings: snapshot.1,
            treatments: snapshot.2,
            deviceStatuses: snapshot.3,
            profiles: snapshot.4,
            batteryHistory: snapshot.5,
            careLinkPatientAliases: options.includesTreatments
                ? UserDefaults.standard.dictionary(forKey: UserDefaults.Key.careLinkPatientAliases.rawValue) as? [String: String] : nil
        )
        let json = try encoder.encode(payload)
        let compressed = try (json as NSData).compressed(using: .lzfse) as Data
        var archive = Self.magic
        if let passphrase = options.passphrase, !passphrase.isEmpty {
            archive.append(contentsOf: [UInt8(1)])
            try archive.append(encoder.encode(BackupCrypto.encrypt(compressed, passphrase: passphrase)))
        } else {
            archive.append(contentsOf: [UInt8(0)])
            archive.append(compressed)
        }
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                fileName(for: manifest.createdAt, isEncrypted: manifest.isPasswordProtected)
            )
        try archive.write(to: outputURL, options: .atomic)
        trace(
            "in createBackup, completed. duration = %{public}@ ms, archive bytes = %{public}@, BG readings = %{public}@, treatments = %{public}@, device status = %{public}@, profiles = %{public}@, settings = %{public}@, accounts = %{public}@, encrypted = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            elapsedMilliseconds(since: startedAt),
            archive.count.description,
            manifest.bgReadingCount.description,
            manifest.treatmentCount.description,
            (manifest.deviceStatusCount ?? 0).description,
            (manifest.profileCount ?? 0).description,
            manifest.includesSettings.description,
            manifest.includesAccounts.description,
            manifest.isPasswordProtected.description
        )
        return CreatedBackup(url: outputURL, manifest: manifest)
    }

    func backupRequiresPassphrase(at url: URL) throws -> Bool {
        let archive = try readArchive(at: url)
        return try protectionFlag(in: archive) == 1
    }

    func inspectBackup(at url: URL, passphrase: String? = nil) throws -> BackupInspection {
        let startedAt = Date()
        trace(
            "in inspectBackup, starting backup inspection",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info
        )
        let archive = try readArchive(at: url)
        let protected = try protectionFlag(in: archive) == 1
        let body = Data(archive.dropFirst(Self.magic.count + 1))
        let compressed: Data
        if protected {
            guard let passphrase, !passphrase.isEmpty else { throw BackupError.missingPassphrase }
            compressed = try BackupCrypto.decrypt(
                decoder.decode(BackupEncryptedData.self, from: body),
                passphrase: passphrase
            )
        } else {
            compressed = body
        }
        let json = try (compressed as NSData).decompressed(using: .lzfse) as Data
        let payload = try decoder.decode(BackupPayload.self, from: json)
        guard payload.manifest.isPasswordProtected == protected else { throw BackupError.invalidFile }
        guard payload.manifest.format == "xdrip-backup" else { throw BackupError.invalidFile }
        guard payload.manifest.formatVersion <= BackupManifest.currentFormatVersion else {
            throw BackupError.unsupportedVersion(payload.manifest.formatVersion)
        }
        try validate(payload)
        trace(
            "in inspectBackup, completed. duration = %{public}@ ms, format version = %{public}@, archive bytes = %{public}@, encrypted = %{public}@, BG readings = %{public}@, treatments = %{public}@, device status = %{public}@, profiles = %{public}@, settings = %{public}@, accounts = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            elapsedMilliseconds(since: startedAt),
            payload.manifest.formatVersion.description,
            archive.count.description,
            protected.description,
            payload.manifest.bgReadingCount.description,
            payload.manifest.treatmentCount.description,
            (payload.manifest.deviceStatusCount ?? payload.deviceStatuses?.count ?? 0).description,
            (payload.manifest.profileCount ?? payload.profiles?.count ?? 0).description,
            payload.manifest.includesSettings.description,
            payload.manifest.includesAccounts.description
        )
        return BackupInspection(payload: payload)
    }

    private func protectionFlag(in archive: Data) throws -> UInt8 {
        guard archive.starts(with: Self.magic), archive.count > Self.magic.count else {
            throw BackupError.invalidFile
        }
        let flag = archive[Self.magic.count]
        guard flag == 0 || flag == 1 else { throw BackupError.invalidFile }
        return flag
    }

    private func readArchive(at url: URL) throws -> Data {
        let accessGranted = url.startAccessingSecurityScopedResource()
        defer {
            if accessGranted { url.stopAccessingSecurityScopedResource() }
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    // MARK: - Restore

    func restore(
        inspection: BackupInspection,
        mode: BackupMergeMode,
        restoresSettings: Bool,
        restoredAccountCategories: Set<BackupAccountCategory>
    ) async throws -> BackupRestoreResult {
        let startedAt = Date()
        let payload = inspection.payload
        trace(
            "in restore, starting. mode = %{public}@, settings = %{public}@, account categories = %{public}@, BG readings = %{public}@, treatments = %{public}@, device status = %{public}@, profiles = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            mode.rawValue,
            restoresSettings.description,
            restoredAccountCategories.count.description,
            payload.manifest.bgReadingCount.description,
            payload.manifest.treatmentCount.description,
            (payload.manifest.deviceStatusCount ?? payload.deviceStatuses?.count ?? 0).description,
            (payload.manifest.profileCount ?? payload.profiles?.count ?? 0).description
        )
        let restoredAccountKeys = restoredAccountCategories.reduce(into: Set<String>()) {
            $0.formUnion($1.keys)
        }
        let accountValues = (payload.accounts ?? [:]).filter { restoredAccountKeys.contains($0.key) }

        let context = coreDataManager.privateChildManagedObjectContext()
        let counts = try await context.perform {
            if mode == .replaceRange {
                try self.deleteExistingData(in: payload, context: context)
            }
            let bgCounts: (added: Int, skipped: Int, firstAddedAt: Date?)
            let treatmentCounts: (added: Int, skipped: Int)
            let deviceStatusCounts: (added: Int, skipped: Int)
            let profileCounts: (added: Int, skipped: Int)
            if mode == .ignore {
                bgCounts = (0, payload.bgReadings.count, nil)
                treatmentCounts = (0, payload.treatments.count)
                deviceStatusCounts = (0, payload.deviceStatuses?.count ?? 0)
                profileCounts = (0, payload.profiles?.count ?? 0)
            } else {
                bgCounts = try self.restoreBgReadings(payload.bgReadings, mode: mode, context: context)
                treatmentCounts = try self.restoreTreatments(payload.treatments, context: context)
                deviceStatusCounts = try self.restoreDeviceStatuses(payload.deviceStatuses ?? [], context: context)
                profileCounts = try self.restoreProfiles(payload.profiles ?? [], context: context)
                try self.restoreBatteryHistory(payload.batteryHistory ?? [], mode: mode, context: context)
            }
            if restoresSettings && payload.settings != nil {
                try self.replaceAlertTypes(payload.alertTypes, context: context)
            }
            try context.save()
            return (bgCounts, treatmentCounts, deviceStatusCounts, profileCounts)
        }
        // Do not report success or update restore state before the database is saved.
        guard coreDataManager.saveChangesSynchronously() else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSPersistentStoreSaveError)
        }

        let restoredValueCounts = try await MainActor.run {
            let restoresPenTreatments = mode != .ignore && payload.treatments.contains { $0.penDoseIdentifier != nil }
            let settings = (payload.settings ?? [:]).filter { entry in
                // A scan boundary can hide doses whose treatments were left out of the restore.
                Self.isPortableSetting(entry.key) && (entry.key != NovoPenDoseImporter.reviewBoundariesKey || restoresPenTreatments)
            }
            let settingsCount = restoresSettings ? try restoreStoredValues(settings) : 0
            if mode != .ignore {
                let defaults = UserDefaults.standard
                if !payload.bgReadings.isEmpty || !payload.treatments.isEmpty
                    || payload.deviceStatuses?.isEmpty == false || payload.profiles?.isEmpty == false {
                    // The restored history may not match the destination's previous gap-fill coverage.
                    for key in [UserDefaults.Key.nightscoutFollowerGapFillLastAuditEndDate,
                                .nightscoutFollowerGapFillSite, .nightscoutFollowerGapFillCoverage] {
                        defaults.removeObject(forKey: key.rawValue)
                    }
                }
                if payload.treatments.contains(where: { $0.careLinkSourceIdentifier != nil }) {
                    defaults.removeObject(forKey: UserDefaults.Key.careLinkTimestampRepairCompleted.rawValue)
                    // Older backups kept aliases in settings. Merge them only with CareLink history.
                    let legacyAliases = try payload.settings?[UserDefaults.Key.careLinkPatientAliases.rawValue]?.decoded() as? [String: String]
                    let incoming = payload.careLinkPatientAliases ?? legacyAliases ?? [:]
                    var aliases = defaults.dictionary(forKey: UserDefaults.Key.careLinkPatientAliases.rawValue) as? [String: String] ?? [:]
                    aliases.merge(incoming) { current, _ in current }
                    defaults.set(aliases, forKey: UserDefaults.Key.careLinkPatientAliases.rawValue)
                    defaults.set(UUID().uuidString, forKey: UserDefaults.Key.careLinkHistoryRestoreGeneration.rawValue)
                }
            }
            let accountsCount = try restoreStoredValues(accountValues)
            return (settingsCount, accountsCount)
        }
        let payloadAccountKeys = Set((payload.accounts ?? [:]).keys)
        let accountStatuses = Dictionary(uniqueKeysWithValues: BackupAccountCategory.allCases.map { category in
            let isAvailable = !category.availabilityKeys.isDisjoint(with: payloadAccountKeys)
            let status: BackupAccountRestoreStatus = if !isAvailable {
                .unavailable
            } else if restoredAccountCategories.contains(category) {
                .restored
            } else {
                .notRestored
            }
            return (category, status)
        })
        let result = BackupRestoreResult(
            bgReadingsAdded: counts.0.added,
            bgReadingsSkipped: counts.0.skipped,
            firstBgReadingAppliedAt: counts.0.firstAddedAt,
            treatmentsAdded: counts.1.added,
            treatmentsSkipped: counts.1.skipped,
            deviceStatusesAdded: counts.2.added,
            deviceStatusesSkipped: counts.2.skipped,
            profilesAdded: counts.3.added,
            profilesSkipped: counts.3.skipped,
            settingsRestored: restoredValueCounts.0,
            accountsRestored: restoredValueCounts.1,
            accountStatuses: accountStatuses
        )
        trace(
            "in restore, completed. duration = %{public}@ ms, BG readings added = %{public}@, BG readings skipped = %{public}@, treatments added = %{public}@, treatments skipped = %{public}@, device status added = %{public}@, device status skipped = %{public}@, profiles added = %{public}@, profiles skipped = %{public}@, settings restored = %{public}@, account values restored = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            elapsedMilliseconds(since: startedAt),
            result.bgReadingsAdded.description,
            result.bgReadingsSkipped.description,
            result.treatmentsAdded.description,
            result.treatmentsSkipped.description,
            result.deviceStatusesAdded.description,
            result.deviceStatusesSkipped.description,
            result.profilesAdded.description,
            result.profilesSkipped.description,
            result.settingsRestored.description,
            result.accountsRestored.description
        )
        return result
    }

    // MARK: - Core Data Export

    private func exportBatteryHistory(context: NSManagedObjectContext) throws -> [BackupBatteryHistorySample] {
        let request = BatteryHistorySample.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "observedAt", ascending: true)]
        return try context.fetch(request).map {
            guard let address = $0.blePeripheral?.address ?? $0.peripheralAddress, !address.isEmpty else {
                throw BackupError.invalidFile
            }
            return BackupBatteryHistorySample(
                id: $0.id, peripheralAddress: address, observedAt: $0.observedAt,
                measurementKindRaw: $0.measurementKindRaw, producerKindRaw: $0.producerKindRaw,
                percentage: $0.percentage?.intValue, batteryStatusRaw: $0.batteryStatusRaw?.intValue,
                dexcomFamilyRaw: $0.dexcomFamilyRaw?.intValue, resistanceRaw: $0.resistanceRaw?.intValue,
                runtimeRaw: $0.runtimeRaw?.intValue, temperatureRaw: $0.temperatureRaw?.intValue,
                voltageARaw: $0.voltageARaw?.intValue, voltageBRaw: $0.voltageBRaw?.intValue,
                utcHourBucketStart: $0.utcHourBucketStart
            )
        }
    }

    private func exportBgReadings(context: NSManagedObjectContext) throws -> [BackupBgReading] {
        let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: true)]
        request.fetchBatchSize = 1000
        return try context.fetch(request).map {
            BackupBgReading(
                id: $0.id,
                timeStamp: $0.timeStamp,
                a: $0.a,
                adjustedValue: $0.adjustedValue?.doubleValue,
                ageAdjustedRawValue: $0.ageAdjustedRawValue,
                backfilledAt: $0.backfilledAt,
                b: $0.b,
                c: $0.c,
                calculatedValue: $0.calculatedValue,
                calculatedValueSlope: $0.calculatedValueSlope,
                calibrationFlag: $0.calibrationFlag,
                deviceName: $0.deviceName,
                finalValue: $0.finalValue,
                hideSlope: $0.hideSlope,
                isSuppressedByFiveMinuteCadence: $0.isSuppressedByFiveMinuteCadence,
                ra: $0.ra,
                rawData: $0.rawData,
                rb: $0.rb,
                rc: $0.rc,
                smoothedValue: $0.smoothedValue?.doubleValue
            )
        }
    }

    private func exportTreatments(context: NSManagedObjectContext) throws -> [BackupTreatment] {
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(TreatmentEntry.date), ascending: true)]
        request.fetchBatchSize = 500
        return try context.fetch(request).map {
            BackupTreatment(
                careLinkSourceIdentifier: $0.careLinkSourceIdentifier,
                penDoseIdentifier: $0.penDoseIdentifier,
                meterReadingIdentifier: $0.meterReadingIdentifier,
                meterReadingQualifier: $0.meterReadingQualifier,
                date: $0.date,
                enteredBy: $0.enteredBy,
                id: $0.id,
                nightscoutEventType: $0.nightscoutEventType,
                notes: $0.notes,
                treatmentDeleted: $0.treatmentdeleted,
                treatmentType: $0.treatmentType.rawValue,
                uploaded: $0.uploaded,
                value: $0.value,
                valueSecondary: $0.valueSecondary
            )
        }
    }

    private func exportDeviceStatuses(context: NSManagedObjectContext) throws -> [BackupNightscoutDeviceStatus] {
        let request: NSFetchRequest<NightscoutDeviceStatusEntry> = NightscoutDeviceStatusEntry.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(NightscoutDeviceStatusEntry.createdAt), ascending: true)]
        request.fetchBatchSize = 500
        return try context.fetch(request).map {
            BackupNightscoutDeviceStatus(
                id: $0.id,
                createdAt: $0.createdAt,
                updatedDate: $0.updatedDate,
                lastCheckedDate: $0.lastCheckedDate,
                lastLoopDate: $0.lastLoopDate,
                timestamp: $0.timestamp,
                device: $0.device,
                appVersion: $0.appVersion,
                activeProfile: $0.activeProfile,
                iob: $0.iob?.doubleValue,
                cob: $0.cob?.doubleValue,
                eventualBG: $0.eventualBG?.doubleValue,
                currentTarget: $0.currentTarget?.doubleValue,
                isf: $0.isf?.doubleValue,
                insulinReq: $0.insulinReq?.doubleValue,
                bolusVolume: $0.bolusVolume?.doubleValue,
                rate: $0.rate?.doubleValue,
                duration: $0.duration?.intValue,
                reason: $0.reason,
                sensitivityRatio: $0.sensitivityRatio?.doubleValue,
                tdd: $0.tdd?.doubleValue,
                error: $0.error,
                overrideActive: $0.overrideActive?.boolValue,
                overrideName: $0.overrideName,
                overrideMinValue: $0.overrideMinValue?.doubleValue,
                overrideMaxValue: $0.overrideMaxValue?.doubleValue,
                overrideMultiplier: $0.overrideMultiplier?.doubleValue,
                pumpBatteryPercent: $0.pumpBatteryPercent?.intValue,
                pumpReservoir: $0.pumpReservoir?.doubleValue,
                pumpIsBolusing: $0.pumpIsBolusing?.boolValue,
                pumpIsSuspended: $0.pumpIsSuspended?.boolValue,
                pumpStatus: $0.pumpStatus,
                pumpStatusTimestamp: $0.pumpStatusTimestamp,
                pumpManufacturer: $0.pumpManufacturer,
                pumpModel: $0.pumpModel,
                uploaderBatteryPercent: $0.uploaderBatteryPercent?.intValue,
                uploaderIsCharging: $0.uploaderIsCharging?.boolValue
            )
        }
    }

    private func exportProfiles(context: NSManagedObjectContext) throws -> [BackupNightscoutProfile] {
        let request: NSFetchRequest<NightscoutProfileEntry> = NightscoutProfileEntry.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(NightscoutProfileEntry.startDate), ascending: true)]
        request.relationshipKeyPathsForPrefetching = ["schedules"]
        request.returnsObjectsAsFaults = false
        request.includesPropertyValues = true
        return try context.fetch(request).map { profile in
            let schedules = (profile.schedules as? Set<NightscoutProfileScheduleEntry> ?? [])
                .sorted {
                    if $0.kind == $1.kind {
                        return $0.timeAsSecondsFromMidnight < $1.timeAsSecondsFromMidnight
                    }
                    return $0.kind < $1.kind
                }
                .map {
                    BackupNightscoutProfileSchedule(
                        kind: $0.kind,
                        timeAsSecondsFromMidnight: $0.timeAsSecondsFromMidnight,
                        value: $0.value
                    )
                }
            return BackupNightscoutProfile(
                id: profile.id,
                startDate: profile.startDate,
                createdAt: profile.createdAt,
                updatedDate: profile.updatedDate,
                lastCheckedDate: profile.lastCheckedDate,
                profileName: profile.profileName,
                enteredBy: profile.enteredBy,
                timezone: profile.timezone,
                dia: profile.dia?.doubleValue,
                isMgDl: profile.isMgDl?.boolValue,
                schedules: schedules
            )
        }
    }

    private func exportAlertTypes(context: NSManagedObjectContext) throws -> [BackupAlertType] {
        let request = NSFetchRequest<AlertType>(entityName: "AlertType")
        return try context.fetch(request).map { alertType in
            let entries = (alertType.alertEntries as? Set<AlertEntry> ?? []).map {
                BackupAlertEntry(
                    alertKind: $0.alertkind,
                    isDisabled: $0.isDisabled,
                    start: $0.start,
                    triggerValue: $0.triggerValue,
                    value: $0.value
                )
            }
            return BackupAlertType(
                enabled: alertType.enabled,
                name: alertType.name,
                overrideMute: alertType.overridemute,
                snooze: alertType.snooze,
                snoozePeriod: alertType.snoozeperiod,
                soundName: alertType.soundname,
                vibrate: alertType.vibrate,
                entries: entries.sorted { $0.start < $1.start },
                repeatSound: alertType.repeatSound
            )
        }
    }

    // MARK: - Core Data Restore

    func restoreBatteryHistory(_ records: [BackupBatteryHistorySample], mode: BackupMergeMode,
                               context: NSManagedObjectContext) throws {
        guard mode != .ignore, !records.isEmpty else { return }
        let peripherals = try context.fetch(BLEPeripheral.fetchRequest())
        // Match by address only. A restore must never create or activate a Bluetooth device.
        for (address, samples) in Dictionary(grouping: records, by: { $0.peripheralAddress.uppercased() }) {
            let peripheral = peripherals.first { $0.address.uppercased() == address }
            let request = BatteryHistorySample.fetchRequest()
            request.predicate = NSPredicate(format: "blePeripheral.address ==[c] %@ OR peripheralAddress ==[c] %@", address, address)
            var existing = try context.fetch(request)
            if mode == .replaceRange, let first = samples.map(\.observedAt).min(), let last = samples.map(\.observedAt).max() {
                for sample in existing where sample.observedAt >= first && sample.observedAt <= last {
                    context.delete(sample)
                }
                existing.removeAll { $0.isDeleted }
            }
            var ids = Set(existing.map(\.id))
            var timestamps = Set(existing.map(\.observedAt))
            var percentageHours = Set(existing.filter {
                $0.measurementKindRaw == BatteryMeasurementKind.percentage.rawValue
            }.map { BatteryHistoryManager.utcHourStart(for: $0.observedAt) })
            for record in samples {
                let hour = record.measurementKindRaw == BatteryMeasurementKind.percentage.rawValue
                    ? BatteryHistoryManager.utcHourStart(for: record.observedAt) : nil
                guard !ids.contains(record.id), !timestamps.contains(record.observedAt),
                      hour.map({ !percentageHours.contains($0) }) ?? true else { continue }
                let sample = BatteryHistorySample(context: context)
                sample.id = record.id
                sample.peripheralAddress = address
                sample.blePeripheral = peripheral
                sample.observedAt = record.observedAt
                sample.measurementKindRaw = record.measurementKindRaw
                sample.producerKindRaw = record.producerKindRaw
                sample.percentage = record.percentage.nsNumber
                sample.batteryStatusRaw = record.batteryStatusRaw.nsNumber
                sample.dexcomFamilyRaw = record.dexcomFamilyRaw.nsNumber
                sample.resistanceRaw = record.resistanceRaw.nsNumber
                sample.runtimeRaw = record.runtimeRaw.nsNumber
                sample.temperatureRaw = record.temperatureRaw.nsNumber
                sample.voltageARaw = record.voltageARaw.nsNumber
                sample.voltageBRaw = record.voltageBRaw.nsNumber
                sample.utcHourBucketStart = hour
                ids.insert(record.id)
                timestamps.insert(record.observedAt)
                if let hour { percentageHours.insert(hour) }
            }
        }
    }

    private func restoreBgReadings(
        _ readings: [BackupBgReading],
        mode: BackupMergeMode,
        context: NSManagedObjectContext
    ) throws -> (added: Int, skipped: Int, firstAddedAt: Date?) {
        let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        let existing = try context.fetch(request)
        var ids = Set(existing.map(\.id))
        let timestamps = existing.map(\.timeStamp).sorted()
        var added = 0
        var skipped = 0
        var firstAddedAt: Date?
        for record in readings {
            let hasNearbyReading = timestamps.contains {
                abs($0.timeIntervalSince(record.timeStamp)) <= 30
            }
            let overlaps: Bool = switch mode {
            case .replaceRange:
                false
            case .fillGaps:
                hasNearbyReading
            case .keepCurrent:
                hasNearbyReading
                    || isInsideCoveredPeriod(record.timeStamp, existingTimestamps: timestamps)
            case .ignore:
                true
            }
            guard !ids.contains(record.id), !overlaps else {
                skipped += 1
                continue
            }
            let reading = BgReading(
                timeStamp: record.timeStamp,
                sensor: nil,
                calibration: nil,
                rawData: record.rawData,
                deviceName: record.deviceName,
                nsManagedObjectContext: context
            )
            reading.id = record.id
            reading.a = record.a
            reading.adjustedValue = record.adjustedValue.map(NSNumber.init(value:))
            reading.ageAdjustedRawValue = record.ageAdjustedRawValue
            reading.backfilledAt = record.backfilledAt
            reading.b = record.b
            reading.c = record.c
            reading.calculatedValue = record.calculatedValue
            reading.calculatedValueSlope = record.calculatedValueSlope
            reading.calibrationFlag = record.calibrationFlag
            reading.hideSlope = record.hideSlope
            reading.isSuppressedByFiveMinuteCadence = record.isSuppressedByFiveMinuteCadence
            reading.ra = record.ra
            reading.rb = record.rb
            reading.rc = record.rc
            reading.smoothedValue = record.smoothedValue.map(NSNumber.init(value:))
            ids.insert(record.id)
            added += 1
            firstAddedAt = min(firstAddedAt ?? record.timeStamp, record.timeStamp)
        }
        return (added, skipped, firstAddedAt)
    }

    private func restoreTreatments(
        _ treatments: [BackupTreatment],
        context: NSManagedObjectContext
    ) throws -> (added: Int, skipped: Int) {
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        let existing = try context.fetch(request)
        var ids = Set(existing.map(\.id).filter { !$0.isEmpty })
        var penDoseIdentifiers = Set(existing.compactMap(\.penDoseIdentifier))
        var meterReadingIdentifiers = Set(existing.compactMap(\.meterReadingIdentifier))
        var fingerprints = Set(existing.map(treatmentFingerprint))
        let unlinkedPenRows = existing.filter { $0.penDoseIdentifier == nil && $0.enteredBy == NovoPenDoseImporter.enteredBy }
        let unlinkedPenRowsByID = Dictionary(unlinkedPenRows.filter { !$0.id.isEmpty }.map { ($0.id, $0) },
                                             uniquingKeysWith: { first, _ in first })
        // Claim exact Nightscout matches before considering rows with the same fingerprint.
        for record in treatments {
            guard let identifier = record.penDoseIdentifier, let row = unlinkedPenRowsByID[record.id],
                  row.penDoseIdentifier == nil, penDoseIdentifiers.insert(identifier).inserted else { continue }
            row.penDoseIdentifier = identifier
        }
        var unlinkedPenRowsByFingerprint: [String: [TreatmentEntry]] = [:]
        for row in unlinkedPenRows where row.penDoseIdentifier == nil {
            unlinkedPenRowsByFingerprint[treatmentFingerprint(row), default: []].append(row)
        }
        var added = 0
        var skipped = 0
        for record in treatments {
            let fingerprint = treatmentFingerprint(record)
            let penDoseAlreadyExists = record.penDoseIdentifier.map(penDoseIdentifiers.contains) ?? false
            let meterReadingAlreadyExists = record.meterReadingIdentifier.map(meterReadingIdentifiers.contains) ?? false
            guard record.id.isEmpty || !ids.contains(record.id), !penDoseAlreadyExists, !meterReadingAlreadyExists,
                  record.penDoseIdentifier != nil || record.meterReadingIdentifier != nil || !fingerprints.contains(fingerprint),
                  let type = TreatmentType(rawValue: record.treatmentType)
            else {
                skipped += 1
                continue
            }
            // A row can represent one archived pen dose. Distinct pen IDs can share a fingerprint.
            if let identifier = record.penDoseIdentifier, let row = unlinkedPenRowsByFingerprint[fingerprint]?.popLast() {
                row.penDoseIdentifier = identifier
                penDoseIdentifiers.insert(identifier)
                skipped += 1
                continue
            }
            let treatment = TreatmentEntry(
                id: record.id,
                date: record.date,
                value: record.value,
                valueSecondary: record.valueSecondary,
                treatmentType: type,
                uploaded: record.uploaded,
                nightscoutEventType: record.nightscoutEventType,
                enteredBy: record.enteredBy,
                notes: record.notes,
                nsManagedObjectContext: context
            )
            treatment.treatmentdeleted = record.treatmentDeleted
            treatment.careLinkSourceIdentifier = record.careLinkSourceIdentifier
            treatment.penDoseIdentifier = record.penDoseIdentifier
            treatment.meterReadingIdentifier = record.meterReadingIdentifier
            treatment.meterReadingQualifier = record.meterReadingQualifier
            if let identifier = record.meterReadingIdentifier { meterReadingIdentifiers.insert(identifier) }
            if let identifier = record.penDoseIdentifier { penDoseIdentifiers.insert(identifier) }
            if !record.id.isEmpty {
                ids.insert(record.id)
            }
            fingerprints.insert(fingerprint)
            added += 1
        }
        return (added, skipped)
    }

    private func restoreDeviceStatuses(
        _ deviceStatuses: [BackupNightscoutDeviceStatus],
        context: NSManagedObjectContext
    ) throws -> (added: Int, skipped: Int) {
        let request: NSFetchRequest<NightscoutDeviceStatusEntry> = NightscoutDeviceStatusEntry.fetchRequest()
        let existing = try context.fetch(request)
        var ids = Set(existing.map(\.id).filter { !$0.isEmpty })
        var createdDates = Set(existing.map(\.createdAt))
        var added = 0
        var skipped = 0

        for record in deviceStatuses {
            guard !ids.contains(record.id), !createdDates.contains(record.createdAt) else {
                skipped += 1
                continue
            }

            let entry = NightscoutDeviceStatusEntry(context: context)
            entry.id = record.id
            entry.createdAt = record.createdAt
            entry.updatedDate = record.updatedDate
            entry.lastCheckedDate = record.lastCheckedDate
            entry.lastLoopDate = record.lastLoopDate
            entry.timestamp = record.timestamp
            entry.device = record.device
            entry.appVersion = record.appVersion
            entry.activeProfile = record.activeProfile
            entry.iob = record.iob.nsNumber
            entry.cob = record.cob.nsNumber
            entry.eventualBG = record.eventualBG.nsNumber
            entry.currentTarget = record.currentTarget.nsNumber
            entry.isf = record.isf.nsNumber
            entry.insulinReq = record.insulinReq.nsNumber
            entry.bolusVolume = record.bolusVolume.nsNumber
            entry.rate = record.rate.nsNumber
            entry.duration = record.duration.nsNumber
            entry.reason = record.reason
            entry.sensitivityRatio = record.sensitivityRatio.nsNumber
            entry.tdd = record.tdd.nsNumber
            entry.error = record.error
            entry.overrideActive = record.overrideActive.nsNumber
            entry.overrideName = record.overrideName
            entry.overrideMinValue = record.overrideMinValue.nsNumber
            entry.overrideMaxValue = record.overrideMaxValue.nsNumber
            entry.overrideMultiplier = record.overrideMultiplier.nsNumber
            entry.pumpBatteryPercent = record.pumpBatteryPercent.nsNumber
            entry.pumpReservoir = record.pumpReservoir.nsNumber
            entry.pumpIsBolusing = record.pumpIsBolusing.nsNumber
            entry.pumpIsSuspended = record.pumpIsSuspended.nsNumber
            entry.pumpStatus = record.pumpStatus
            entry.pumpStatusTimestamp = record.pumpStatusTimestamp
            entry.pumpManufacturer = record.pumpManufacturer
            entry.pumpModel = record.pumpModel
            entry.uploaderBatteryPercent = record.uploaderBatteryPercent.nsNumber
            entry.uploaderIsCharging = record.uploaderIsCharging.nsNumber

            ids.insert(record.id)
            createdDates.insert(record.createdAt)
            added += 1
        }

        return (added, skipped)
    }

    private func restoreProfiles(
        _ profiles: [BackupNightscoutProfile],
        context: NSManagedObjectContext
    ) throws -> (added: Int, skipped: Int) {
        let request: NSFetchRequest<NightscoutProfileEntry> = NightscoutProfileEntry.fetchRequest()
        let existing = try context.fetch(request)
        var ids = Set(existing.map(\.id).filter { !$0.isEmpty })
        var startDates = Set(existing.map(\.startDate))
        var added = 0
        var skipped = 0

        for record in profiles {
            guard !ids.contains(record.id), !startDates.contains(record.startDate) else {
                skipped += 1
                continue
            }

            let entry = NightscoutProfileEntry(context: context)
            entry.id = record.id
            entry.startDate = record.startDate
            entry.createdAt = record.createdAt
            entry.updatedDate = record.updatedDate
            entry.lastCheckedDate = record.lastCheckedDate
            entry.profileName = record.profileName
            entry.enteredBy = record.enteredBy
            entry.timezone = record.timezone
            entry.dia = record.dia.nsNumber
            entry.isMgDl = record.isMgDl.nsNumber

            for schedule in record.schedules {
                let scheduleEntry = NightscoutProfileScheduleEntry(context: context)
                scheduleEntry.kind = schedule.kind
                scheduleEntry.timeAsSecondsFromMidnight = schedule.timeAsSecondsFromMidnight
                scheduleEntry.value = schedule.value
                scheduleEntry.profile = entry
            }

            ids.insert(record.id)
            startDates.insert(record.startDate)
            added += 1
        }

        return (added, skipped)
    }

    private func replaceAlertTypes(_ alertTypes: [BackupAlertType], context: NSManagedObjectContext) throws {
        try context.fetch(NSFetchRequest<AlertEntry>(entityName: "AlertEntry")).forEach(context.delete)
        try context.fetch(NSFetchRequest<AlertType>(entityName: "AlertType")).forEach(context.delete)
        for record in alertTypes {
            let alertType = AlertType(
                enabled: record.enabled,
                name: record.name,
                overrideMute: record.overrideMute,
                snooze: record.snooze,
                snoozePeriod: Int(record.snoozePeriod),
                vibrate: record.vibrate,
                soundName: record.soundName,
                alertEntries: nil,
                nsManagedObjectContext: context,
                repeatSound: record.repeatSound ?? false
            )
            for entry in record.entries {
                guard let kind = AlertKind(rawValue: Int(entry.alertKind)) else { continue }
                _ = AlertEntry(
                    isDisabled: entry.isDisabled,
                    value: Int(entry.value),
                    triggerValue: Int(entry.triggerValue),
                    alertKind: kind,
                    start: Int(entry.start),
                    alertType: alertType,
                    nsManagedObjectContext: context
                )
            }
        }
    }

    private func deleteExistingData(in payload: BackupPayload, context: NSManagedObjectContext) throws {
        if let first = payload.manifest.firstBgReadingDate, let last = payload.manifest.lastBgReadingDate {
            let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
            request.predicate = NSPredicate(format: "timeStamp >= %@ AND timeStamp <= %@", first as NSDate, last as NSDate)
            try context.fetch(request).forEach(context.delete)
        }
        if let first = payload.treatments.map(\.date).min(), let last = payload.treatments.map(\.date).max() {
            let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
            request.predicate = NSPredicate(format: "date >= %@ AND date <= %@", first as NSDate, last as NSDate)
            try context.fetch(request).forEach(context.delete)
        }

        if let first = payload.deviceStatuses?.map(\.createdAt).min(), let last = payload.deviceStatuses?.map(\.createdAt).max() {
            let request: NSFetchRequest<NightscoutDeviceStatusEntry> = NightscoutDeviceStatusEntry.fetchRequest()
            request.predicate = NSPredicate(format: "createdAt >= %@ AND createdAt <= %@", first as NSDate, last as NSDate)
            try context.fetch(request).forEach(context.delete)
        }

        if let first = payload.profiles?.map(\.startDate).min(), let last = payload.profiles?.map(\.startDate).max() {
            let request: NSFetchRequest<NightscoutProfileEntry> = NightscoutProfileEntry.fetchRequest()
            request.predicate = NSPredicate(format: "startDate >= %@ AND startDate <= %@", first as NSDate, last as NSDate)
            try context.fetch(request).forEach(context.delete)
        }
    }

    // MARK: - Validation and Matching

    private func validateFinalValue(_ reading: BackupBgReading) throws {
        // finalValue is calculated rather than stored by Core Data, so verify its source values here.
        let reproduced = reading.smoothedValue ?? reading.adjustedValue ?? reading.calculatedValue
        guard abs(reproduced - reading.finalValue) < 0.000_001 else {
            throw BackupError.finalValueMismatch(reading.id)
        }
    }

    private func validate(_ payload: BackupPayload) throws {
        let manifest = payload.manifest
        let firstBgReadingDate = payload.bgReadings.map(\.timeStamp).min()
        let lastBgReadingDate = payload.bgReadings.map(\.timeStamp).max()
        let firstTreatmentDate = payload.treatments.map(\.date).min()
        let deviceStatuses = payload.deviceStatuses ?? []
        let profiles = payload.profiles ?? []
        let firstDeviceStatusDate = deviceStatuses.map(\.createdAt).min()
        let firstProfileDate = profiles.map(\.startDate).min()
        guard manifest.bgReadingCount == payload.bgReadings.count,
              manifest.treatmentCount == payload.treatments.count,
              (manifest.deviceStatusCount ?? deviceStatuses.count) == deviceStatuses.count,
              (manifest.profileCount ?? profiles.count) == profiles.count,
              manifest.firstBgReadingDate == firstBgReadingDate,
              manifest.lastBgReadingDate == lastBgReadingDate,
              manifest.firstTreatmentDate == firstTreatmentDate,
              (manifest.firstDeviceStatusDate ?? firstDeviceStatusDate) == firstDeviceStatusDate,
              (manifest.firstProfileDate ?? firstProfileDate) == firstProfileDate,
              manifest.includesSettings == (payload.settings != nil),
              manifest.includesAccounts == (payload.accounts?.isEmpty == false),
              manifest.includesSettings || payload.alertTypes.isEmpty,
              payload.treatments.allSatisfy({ TreatmentType(rawValue: $0.treatmentType) != nil }),
              profiles.allSatisfy({ profile in
                  profile.schedules.allSatisfy { NightscoutProfileScheduleKind(rawValue: $0.kind) != nil }
              })
        else {
            throw BackupError.invalidFile
        }

        guard (payload.batteryHistory ?? []).allSatisfy({
            !$0.id.isEmpty && !$0.peripheralAddress.isEmpty
                && ($0.percentage.map { (0 ... 100).contains($0) } ?? true)
                && [$0.batteryStatusRaw, $0.dexcomFamilyRaw].compactMap { $0 }.allSatisfy { Int16(exactly: $0) != nil }
                && [$0.resistanceRaw, $0.runtimeRaw, $0.temperatureRaw, $0.voltageARaw, $0.voltageBRaw]
                    .compactMap { $0 }.allSatisfy { Int32(exactly: $0) != nil }
        }) else { throw BackupError.invalidFile }
        try payload.bgReadings.forEach(validateFinalValue)
        try payload.settings?.values.forEach { _ = try $0.decoded() }
        try payload.accounts?.values.forEach { _ = try $0.decoded() }
    }

    private func isInsideCoveredPeriod(_ date: Date, existingTimestamps: [Date]) -> Bool {
        guard let first = existingTimestamps.first, let last = existingTimestamps.last,
              date >= first, date <= last else { return false }
        var previous = first
        for current in existingTimestamps.dropFirst() {
            if date >= previous, date <= current {
                return current.timeIntervalSince(previous) <= 15 * 60
            }
            previous = current
        }
        return false
    }

    private func treatmentFingerprint(_ treatment: TreatmentEntry) -> String {
        treatmentFingerprint(BackupTreatment(
            careLinkSourceIdentifier: treatment.careLinkSourceIdentifier,
            penDoseIdentifier: treatment.penDoseIdentifier,
            meterReadingIdentifier: treatment.meterReadingIdentifier,
            meterReadingQualifier: treatment.meterReadingQualifier,
            date: treatment.date,
            enteredBy: treatment.enteredBy,
            id: treatment.id,
            nightscoutEventType: treatment.nightscoutEventType,
            notes: treatment.notes,
            treatmentDeleted: treatment.treatmentdeleted,
            treatmentType: treatment.treatmentType.rawValue,
            uploaded: treatment.uploaded,
            value: treatment.value,
            valueSecondary: treatment.valueSecondary
        ))
    }

    private func treatmentFingerprint(_ treatment: BackupTreatment) -> String {
        if let identifier = treatment.meterReadingIdentifier { return identifier }
        let timestampBucket = Int64(treatment.date.timeIntervalSince1970 / 30)
        let notes = treatment.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "\(timestampBucket)|\(treatment.treatmentType)|\(treatment.value)|\(treatment.valueSecondary)|\(notes)"
    }

    // MARK: - User Defaults

    static func isPortableSetting(_ key: String) -> Bool {
        !accountKeys.contains(key) && !excludedSettingKeys.contains(key)
            && !key.hasPrefix(UserDefaults.Key.dexcomG7PairingCode.rawValue + "-")
            && !key.hasPrefix(UserDefaults.Key.dexcomG7BluetoothSlot.rawValue + "-")
    }

    private func storedSettings() throws -> [String: BackupPropertyListValue] {
        let values = persistentDefaults().filter { Self.isPortableSetting($0.key) }
        return try values.mapValues(BackupPropertyListValue.init)
    }

    private func storedValues(including includedKeys: Set<String>) throws -> [String: BackupPropertyListValue] {
        let values = persistentDefaults().filter { includedKeys.contains($0.key) }
        return try values.mapValues(BackupPropertyListValue.init)
    }

    private func persistentDefaults() -> [String: Any] {
        guard let identifier = Bundle.main.bundleIdentifier else { return [:] }
        return UserDefaults.standard.persistentDomain(forName: identifier) ?? [:]
    }

    private func restoreStoredValues(_ values: [String: BackupPropertyListValue]) throws -> Int {
        let defaults = UserDefaults.standard
        for (key, value) in values {
            let decoded = try value.decoded()
            if key == UserDefaults.Key.loopShareType.rawValue,
               decoded as? Int != defaults.loopShareType.rawValue {
                // A restored target needs its own consent to receive smoothed readings.
                defaults.loopShareSmoothedLatestReading = false
            }
            defaults.set(decoded, forKey: key)
        }
        defaults.migrateLegacyNovoPenRegistrations()
        return values.count
    }

    // MARK: - File Naming

    private func fileName(for date: Date, isEncrypted: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        let encryptionSuffix = isEncrypted ? "_encrypted" : ""
        return "\(ConstantsHomeView.applicationName)_\(formatter.string(from: date))\(encryptionSuffix).xdripbackup"
    }

    private func elapsedMilliseconds(since startDate: Date) -> String {
        Int(Date().timeIntervalSince(startDate) * 1000).description
    }
}

private extension Optional where Wrapped == Double {
    var nsNumber: NSNumber? {
        map { NSNumber(value: $0) }
    }
}

private extension Optional where Wrapped == Int {
    var nsNumber: NSNumber? {
        map { NSNumber(value: $0) }
    }
}

private extension Optional where Wrapped == Bool {
    var nsNumber: NSNumber? {
        map { NSNumber(value: $0) }
    }
}
