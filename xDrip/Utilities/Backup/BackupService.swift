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
        // What was sent or missed belongs to the readings of this installation.
        BgReadingsAccessor.stateKey(of: .nightscout), BgReadingsAccessor.stateKey(of: .dexcomShare),
        HealthKitManager.missedWatchReadingsKey,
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
        UserDefaults.Key.libreLinkUpManuallyLoggedOut.rawValue,
        UserDefaults.Key.libreLinkUpSensorStartDateUploadedToNS.rawValue,
        UserDefaults.Key.libreLinkUpCountry.rawValue,
        UserDefaults.Key.libreLinkUpVersion.rawValue,
        UserDefaults.Key.careLinkVersion.rawValue,
        UserDefaults.Key.libreLinkUpReAcceptNeeded.rawValue,
        UserDefaults.Key.libreLinkUpIs15DaySensor.rawValue,
        UserDefaults.Key.snoozeAllAlertsFromDate.rawValue,
        UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue,
        UserDefaults.Key.enableAdjustment.rawValue,
        UserDefaults.Key.enableGlucoseAdjustment.rawValue,
        UserDefaults.Key.enableCurveAdjustment.rawValue,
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
        Libre3IdentityStore.installationMarker,
        UserDefaults.Key.timeStampOfLastHeartBeat.rawValue,
        UserDefaults.Key.updateSnoozeStatus.rawValue,
        UserDefaults.Key.calenderId.rawValue,
        UserDefaults.Key.calendarFollowStatus.rawValue,
        UserDefaults.Key.calendarFollowLastRead.rawValue,
        UserDefaults.Key.calendarShareStatus.rawValue,
        UserDefaults.Key.calendarShareLastUpload.rawValue,
        UserDefaults.Key.dexcomG7PairingCode.rawValue,
        UserDefaults.Key.dexcomG7BluetoothSlot.rawValue,
        UserDefaults.Key.didMigrateAlertSnoozePeriodsToReducedOptions.rawValue,
        UserDefaults.Key.notLoopingAlertChanged.rawValue,
        "alarmPlaybackCycle",
        "sensorExpiryReminderState",
        "CGMBubbleTransmitterLastGlucoseDate",
        "ContactImageManager.contactIdentifier",
        "dexcomShareDirectWatchBackfillReceipts",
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
        let settings = options.includesSettings ? try storedSettings(includesTreatments: options.includesTreatments) : nil
        guard !options.includesAccounts || options.passphrase?.isEmpty == false else {
            throw BackupError.missingPassphrase
        }
        let accountSnapshot = options.includesAccounts ? try storedAccounts() : nil
        let accounts = accountSnapshot?.isEmpty == false ? accountSnapshot : nil

        let context = coreDataManager.privateChildManagedObjectContext()
        let includesLoopData = options.includesBgReadings || options.includesTreatments
        let snapshot = try await context.perform {
            let alertTypes = options.includesSettings ? try self.exportAlertTypes(context: context) : nil
            let bgReadings = options.includesBgReadings ? try self.exportBgReadings(context: context) : []
            let treatments = options.includesTreatments ? try self.exportTreatments(context: context) : []
            let deviceStatuses = includesLoopData ? try self.exportDeviceStatuses(context: context) : []
            let profiles = includesLoopData ? try self.exportProfiles(context: context) : []
            // Battery history travels with glucose history, without restoring device connections.
            let batteryHistory = options.includesBgReadings ? try self.exportBatteryHistory(context: context) : nil
            let sensorHistory = options.includesBgReadings ? try self.exportSensorHistory(context: context) : nil
            return (alertTypes, bgReadings, treatments, deviceStatuses, profiles, batteryHistory, sensorHistory)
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
                ? UserDefaults.standard.dictionary(forKey: UserDefaults.Key.careLinkPatientAliases.rawValue) as? [String: String] : nil,
            sensorHistory: snapshot.6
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
        // Keep a second export in the same minute from overwriting the first share.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory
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
        guard payload.manifest.isPasswordProtected == protected,
              protected || payload.accounts?.isEmpty != false else { throw BackupError.invalidFile }
        guard payload.manifest.format == "xdrip-backup" else { throw BackupError.invalidFile }
        guard (1 ... BackupManifest.currentFormatVersion).contains(payload.manifest.formatVersion) else {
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
        let accountValues = try inspection.restorableAccounts.filter { restoredAccountKeys.contains($0.key) }
            .mapValues { try $0.decoded() }
        let restoresPenTreatments = mode != .ignore && payload.treatments.contains { $0.penDoseIdentifier != nil }
        let settings = try (restoresSettings ? payload.settings ?? [:] : [:]).filter { entry in
            // A scan boundary can hide doses whose treatments were left out of the restore.
            Self.isPortableSetting(entry.key) && (entry.key != NovoPenDoseImporter.reviewBoundariesKey || restoresPenTreatments)
        }.mapValues { try $0.decoded() }
        let restoresCareLink = mode != .ignore && payload.treatments.contains { $0.careLinkSourceIdentifier != nil }
        let careLinkAliases = try restoresCareLink ? payload.careLinkPatientAliases
            ?? (payload.settings?[UserDefaults.Key.careLinkPatientAliases.rawValue]?.decoded() as? [String: String])
            ?? [:] : [:]

        let alertTypes = restoresSettings && payload.settings != nil ? payload.alertTypes : nil
        let restoresHistory = mode != .ignore && (
            !payload.bgReadings.isEmpty || !payload.treatments.isEmpty
                || payload.deviceStatuses?.isEmpty == false || payload.profiles?.isEmpty == false
                || payload.sensorHistory?.isEmpty == false || payload.batteryHistory?.isEmpty == false
        )
        let context = coreDataManager.privateChildManagedObjectContext()
        let counts = try await context.perform {
            if mode == .replaceRange {
                try self.deleteExistingData(in: payload, context: context)
            }
            let bgCounts: (added: Int, skipped: Int, firstAddedAt: Date?, newAutomatic: [String: Double])
            let treatmentCounts: (added: Int, skipped: Int)
            let deviceStatusCounts: (added: Int, skipped: Int)
            let profileCounts: (added: Int, skipped: Int)
            if !restoresHistory {
                bgCounts = (0, payload.bgReadings.count, nil, [:])
                treatmentCounts = (0, payload.treatments.count)
                deviceStatusCounts = (0, payload.deviceStatuses?.count ?? 0)
                profileCounts = (0, payload.profiles?.count ?? 0)
            } else {
                let history = try self.restoreSensorHistory(payload.sensorHistory ?? [], archivedAt: payload.manifest.createdAt, context: context)
                bgCounts = try self.restoreBgReadings(payload.bgReadings, mode: mode, sensors: history.sensors,
                                                     calibrations: history.calibrations, preservesLocalMetadata: payload.manifest.formatVersion == 1,
                                                     context: context)
                treatmentCounts = try self.restoreTreatments(payload.treatments, mode: mode, context: context)
                deviceStatusCounts = try self.restoreDeviceStatuses(payload.deviceStatuses ?? [], context: context)
                profileCounts = try self.restoreProfiles(payload.profiles ?? [], context: context)
                try self.restoreBatteryHistory(payload.batteryHistory ?? [], mode: mode, context: context)
            }
            if let alertTypes {
                try self.replaceAlertTypes(alertTypes, context: context)
            }
            if context.hasChanges { try context.save() }
            return (bgCounts, treatmentCounts, deviceStatusCounts, profileCounts)
        }
        // Leave pending app edits alone when the restore only writes defaults.
        if restoresHistory || alertTypes != nil {
            guard coreDataManager.saveChangesSynchronously() else {
                throw NSError(domain: NSCocoaErrorDomain, code: NSPersistentStoreSaveError)
            }
        }

        await MainActor.run {
            restoreStoredValues(settings)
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
                if restoresCareLink {
                    defaults.removeObject(forKey: UserDefaults.Key.careLinkTimestampRepairCompleted.rawValue)
                    // Older backups kept aliases in settings. Merge them only with CareLink history.
                    var aliases = defaults.dictionary(forKey: UserDefaults.Key.careLinkPatientAliases.rawValue) as? [String: String] ?? [:]
                    aliases.merge(careLinkAliases) { current, _ in current }
                    defaults.set(aliases, forKey: UserDefaults.Key.careLinkPatientAliases.rawValue)
                    defaults.set(UUID().uuidString, forKey: UserDefaults.Key.careLinkHistoryRestoreGeneration.rawValue)
                }
            }
            restoreStoredValues(accountValues)
            if !counts.0.newAutomatic.isEmpty { NotificationCenter.default.post(name: .automaticReadingsRestored, object: counts.0.newAutomatic) }
        }
        let accountStatuses = Dictionary(uniqueKeysWithValues: BackupAccountCategory.allCases.map { category in
            let isAvailable = inspection.availableAccountCategories.contains(category)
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
            settingsRestored: settings.count,
            accountsRestored: accountValues.count,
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
        // These count as sent only for the addresses of this installation, like the automatic readings themselves.
        let (inNightscout, inDexcomShare) = (BgReadingsAccessor.sentByWatch(to: .nightscout), BgReadingsAccessor.sentByWatch(to: .dexcomShare))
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
                finalValue: $0.historicalValue,
                hideSlope: $0.hideSlope,
                isSuppressedByFiveMinuteCadence: $0.isSuppressedByFiveMinuteCadence,
                ra: $0.ra,
                rawData: $0.rawData,
                rb: $0.rb,
                rc: $0.rc,
                smoothedValue: $0.smoothedValue?.doubleValue,
                sensorID: $0.sensor?.id,
                calibrationID: $0.calibration?.id,
                valueIsFromWatch: $0.valueIsFromWatch ? true : nil,
                watchReceivedAt: $0.watchReceivedAt,
                watchCollectedAt: $0.watchCollectedAt,
                phoneCollectedLive: $0.phoneCollectedLive?.boolValue,
                watchCollectedLive: $0.watchCollectedLive?.boolValue,
                watchAdjustedValue: $0.watchAdjustedValue?.doubleValue,
                usesWatchCollectedAdjustment: $0.usesWatchCollectedAdjustment?.boolValue,
                watchNightscoutOwned: $0.watchNightscoutOwned && !inNightscout.contains($0.timeStamp) ? true : nil,
                watchDexcomShareOwned: $0.watchDexcomShareOwned && !inDexcomShare.contains($0.timeStamp) ? true : nil
            )
        }
    }

    private func exportSensorHistory(context: NSManagedObjectContext) throws -> [BackupSensor] {
        try context.fetch(Sensor.fetchRequest()).map { sensor in
            let calibrations = (sensor.calibrations?.allObjects as? [Calibration] ?? []).map {
                BackupCalibration(
                    id: $0.id, timeStamp: $0.timeStamp, rawTimeStamp: $0.rawTimeStamp,
                    adjustedRawValue: $0.adjustedRawValue, bg: $0.bg, distanceFromEstimate: $0.distanceFromEstimate,
                    estimateRawAtTimeOfCalibration: $0.estimateRawAtTimeOfCalibration, intercept: $0.intercept,
                    possibleBad: $0.possibleBad, rawValue: $0.rawValue, sensorConfidence: $0.sensorConfidence,
                    slope: $0.slope, slopeConfidence: $0.slopeConfidence, deviceName: $0.deviceName,
                    sentToTransmitter: $0.sentToTransmitter, acceptedByTransmitter: $0.acceptedByTransmitter
                )
            }
            let noiseSamples = (sensor.noiseSamples?.allObjects as? [SensorNoiseSample] ?? []).map {
                BackupSensorNoiseSample(id: $0.id, timeStamp: $0.timeStamp, longTermNoise: $0.longTermNoise?.doubleValue,
                                        shortTermNoise: $0.shortTermNoise?.doubleValue, stateRaw: $0.stateRaw)
            }
            return BackupSensor(
                id: sensor.id, startDate: sensor.startDate, endDate: sensor.endDate, uploadedToNS: sensor.uploadedToNS,
                sensorSerialNumber: sensor.sensorSerialNumber, sensorLabelCode: sensor.sensorLabelCode,
                sensorLotNumber: sensor.sensorLotNumber, requestedSensorCode: sensor.requestedSensorCode,
                sensorCalibrationModeRaw: sensor.sensorCalibrationModeRaw,
                sensorSessionOriginRaw: sensor.sensorSessionOriginRaw, longTermNoise: sensor.longTermNoise?.doubleValue,
                longTermNoiseCoverage: sensor.longTermNoiseCoverage, shortTermNoise: sensor.shortTermNoise?.doubleValue,
                shortTermNoiseCoverage: sensor.shortTermNoiseCoverage, noiseAlgorithmVersion: sensor.noiseAlgorithmVersion,
                noiseHistoryIsComplete: sensor.noiseHistoryIsComplete, noiseLatestReadingAt: sensor.noiseLatestReadingAt,
                noiseStateRaw: sensor.noiseStateRaw, noiseUpdatedAt: sensor.noiseUpdatedAt,
                calibrations: calibrations, noiseSamples: noiseSamples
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

    private func restoreSensorHistory(
        _ history: [BackupSensor],
        archivedAt: Date,
        context: NSManagedObjectContext
    ) throws -> (sensors: [String: Sensor], calibrations: [String: Calibration]) {
        guard !history.isEmpty else { return ([:], [:]) }
        let existingSensors = try context.fetch(Sensor.fetchRequest())
        var sensors = Dictionary(existingSensors.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let existingCalibrations = try context.fetch(Calibration.fetchRequest())
        var calibrations = Dictionary(existingCalibrations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var noiseSampleIDs = Set(try context.fetch(SensorNoiseSample.fetchRequest()).map(\.id))

        for record in history {
            let sensor: Sensor
            if let existing = sensors[record.id] {
                // History cannot change the active session or its calibration.
                guard existing.endDate != nil else { continue }
                sensor = existing
            } else {
                sensor = Sensor(startDate: record.startDate, nsManagedObjectContext: context)
                sensor.id = record.id
                sensor.endDate = record.endDate ?? max(record.startDate, archivedAt)
                sensor.uploadedToNS = record.uploadedToNS
                sensor.sensorSerialNumber = record.sensorSerialNumber
                sensor.sensorLabelCode = record.sensorLabelCode
                sensor.sensorLotNumber = record.sensorLotNumber
                sensor.requestedSensorCode = record.requestedSensorCode
                sensor.sensorCalibrationModeRaw = record.sensorCalibrationModeRaw
                sensor.sensorSessionOriginRaw = record.sensorSessionOriginRaw
                sensor.longTermNoise = record.longTermNoise.nsNumber
                sensor.longTermNoiseCoverage = record.longTermNoiseCoverage
                sensor.shortTermNoise = record.shortTermNoise.nsNumber
                sensor.shortTermNoiseCoverage = record.shortTermNoiseCoverage
                sensor.noiseAlgorithmVersion = record.noiseAlgorithmVersion
                sensor.noiseHistoryIsComplete = record.noiseHistoryIsComplete
                sensor.noiseLatestReadingAt = record.noiseLatestReadingAt
                sensor.noiseStateRaw = record.noiseStateRaw
                sensor.noiseUpdatedAt = record.noiseUpdatedAt
                sensors[record.id] = sensor
            }
            for record in record.calibrations where calibrations[record.id] == nil {
                let calibration = Calibration(
                    timeStamp: record.timeStamp, sensor: sensor, bg: record.bg, rawValue: record.rawValue,
                    adjustedRawValue: record.adjustedRawValue, sensorConfidence: record.sensorConfidence,
                    rawTimeStamp: record.rawTimeStamp ?? record.timeStamp, slope: record.slope, intercept: record.intercept,
                    distanceFromEstimate: record.distanceFromEstimate, estimateRawAtTimeOfCalibration: record.estimateRawAtTimeOfCalibration,
                    slopeConfidence: record.slopeConfidence, deviceName: record.deviceName, nsManagedObjectContext: context
                )
                calibration.id = record.id
                calibration.rawTimeStamp = record.rawTimeStamp
                calibration.possibleBad = record.possibleBad
                calibration.sentToTransmitter = record.sentToTransmitter
                calibration.acceptedByTransmitter = record.acceptedByTransmitter
                calibrations[record.id] = calibration
            }
            for record in record.noiseSamples where noiseSampleIDs.insert(record.id).inserted {
                let sample = NSEntityDescription.insertNewObject(forEntityName: "SensorNoiseSample", into: context) as! SensorNoiseSample
                sample.id = record.id
                sample.timeStamp = record.timeStamp
                sample.longTermNoise = record.longTermNoise.nsNumber
                sample.shortTermNoise = record.shortTermNoise.nsNumber
                sample.stateRaw = record.stateRaw
                sample.sensorID = sensor.id
                sample.sensor = sensor
            }
        }
        return (sensors, calibrations)
    }

    private func restoreBgReadings(
        _ readings: [BackupBgReading],
        mode: BackupMergeMode,
        sensors: [String: Sensor],
        calibrations: [String: Calibration],
        preservesLocalMetadata: Bool,
        context: NSManagedObjectContext
    ) throws -> (added: Int, skipped: Int, firstAddedAt: Date?, newAutomatic: [String: Double]) {
        let sortedReadings = readings.sorted { $0.timeStamp < $1.timeStamp }
        guard let first = sortedReadings.first?.timeStamp, let last = sortedReadings.last?.timeStamp else { return (0, 0, nil, [:]) }
        let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        let existing = try context.fetch(request)
        var ids = Set<String>()
        var replacements: [String: BgReading] = [:]
        let incomingIDs = mode == .replaceRange ? Set(readings.map(\.id)) : []
        for reading in existing {
            if mode == .replaceRange, (first ... last).contains(reading.timeStamp) {
                if incomingIDs.contains(reading.id), replacements[reading.id] == nil {
                    replacements[reading.id] = reading
                } else {
                    context.delete(reading)
                }
            } else {
                ids.insert(reading.id)
            }
        }
        let timestamps = mode == .replaceRange ? [] : existing.map(\.timeStamp).sorted()
        var next = 0
        var added = 0
        var skipped = 0
        var firstAddedAt: Date?
        var newAutomatic = [(String, Double)]()
        for record in sortedReadings {
            while next < timestamps.count && timestamps[next] < record.timeStamp { next += 1 }
            let previous = next > 0 ? timestamps[next - 1] : nil
            let following = next < timestamps.count ? timestamps[next] : nil
            let hasNearbyReading = previous.map { record.timeStamp.timeIntervalSince($0) <= 30 } == true
                || following.map { $0.timeIntervalSince(record.timeStamp) <= 30 } == true
            let isInsideCoveredPeriod = if let previous, let following {
                following.timeIntervalSince(previous) <= 15 * 60
            } else {
                false
            }
            let overlaps: Bool = switch mode {
            case .replaceRange:
                false
            case .fillGaps:
                hasNearbyReading
            case .keepCurrent:
                hasNearbyReading || isInsideCoveredPeriod
            case .ignore:
                true
            }
            guard !ids.contains(record.id), !overlaps else {
                skipped += 1
                continue
            }
            let sensor = record.sensorID.flatMap { sensors[$0] }
            let calibration = record.calibrationID.flatMap { calibrations[$0] }
            let reading = replacements[record.id] ?? BgReading(
                timeStamp: record.timeStamp,
                sensor: nil,
                calibration: nil,
                rawData: record.rawData,
                deviceName: record.deviceName,
                nsManagedObjectContext: context
            )
            reading.id = record.id
            reading.timeStamp = record.timeStamp
            reading.rawData = record.rawData
            reading.deviceName = record.deviceName
            if !preservesLocalMetadata || sensor != nil {
                reading.sensor = sensor
                reading.calibration = calibration?.sensor == sensor ? calibration : nil
            }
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
            if !preservesLocalMetadata {
                reading.valueIsFromWatch = record.valueIsFromWatch ?? false
                reading.watchReceivedAt = record.watchReceivedAt
                reading.watchCollectedAt = record.watchCollectedAt
                reading.phoneCollectedLive = record.phoneCollectedLive.nsNumber
                reading.watchCollectedLive = record.watchCollectedLive.nsNumber
                reading.watchAdjustedValue = record.watchAdjustedValue.nsNumber
                reading.usesWatchCollectedAdjustment = record.usesWatchCollectedAdjustment.nsNumber
                // Another address or account may have got an automatic reading.
                reading.watchNightscoutOwned = record.watchNightscoutOwned == true && !reading.isAutomaticWatchReading
                reading.watchDexcomShareOwned = record.watchDexcomShareOwned == true && !reading.isAutomaticWatchReading
            }
            // Apple Health had the ones that were here before, and the user can have deleted them there.
            if reading.isAutomaticWatchReading, replacements[record.id] == nil, !reading.isSuppressedByFiveMinuteCadence, reading.calculatedValue > 0 {
                newAutomatic.append((record.id, reading.historicalValue))
            }
            ids.insert(record.id)
            added += 1
            firstAddedAt = min(firstAddedAt ?? record.timeStamp, record.timeStamp)
        }
        return (added, skipped, firstAddedAt, Dictionary(uniqueKeysWithValues: newAutomatic.suffix(HealthKitManager.maximumMissedReadings)))
    }

    private func restoreTreatments(
        _ treatments: [BackupTreatment],
        mode: BackupMergeMode,
        context: NSManagedObjectContext
    ) throws -> (added: Int, skipped: Int) {
        guard !treatments.isEmpty else { return (0, 0) }
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        var replacedByID: [String: (pen: String?, meter: String?, qualifier: String?, careLink: String?)] = [:]
        if mode == .replaceRange, let first = treatments.map(\.date).min(), let last = treatments.map(\.date).max() {
            request.predicate = NSPredicate(format: "date >= %@ AND date <= %@", first as NSDate, last as NSDate)
            for row in try context.fetch(request) {
                if !row.id.isEmpty {
                    replacedByID[row.id] = (row.penDoseIdentifier, row.meterReadingIdentifier, row.meterReadingQualifier, row.careLinkSourceIdentifier)
                }
                context.delete(row)
            }
            request.predicate = nil
        }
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
            // Older backups did not carry source identities. Keep them on exact matches.
            let replaced = replacedByID[record.id]
            let penDoseIdentifier = record.penDoseIdentifier ?? replaced?.pen
            let meterReadingIdentifier = record.meterReadingIdentifier ?? replaced?.meter
            let penDoseAlreadyExists = penDoseIdentifier.map(penDoseIdentifiers.contains) ?? false
            let meterReadingAlreadyExists = meterReadingIdentifier.map(meterReadingIdentifiers.contains) ?? false
            guard record.id.isEmpty || !ids.contains(record.id), !penDoseAlreadyExists, !meterReadingAlreadyExists,
                  penDoseIdentifier != nil || meterReadingIdentifier != nil || !fingerprints.contains(fingerprint),
                  let type = TreatmentType(rawValue: record.treatmentType)
            else {
                skipped += 1
                continue
            }
            // A row can represent one archived pen dose. Distinct pen IDs can share a fingerprint.
            if let identifier = penDoseIdentifier, let row = unlinkedPenRowsByFingerprint[fingerprint]?.popLast() {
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
            treatment.careLinkSourceIdentifier = record.careLinkSourceIdentifier ?? replaced?.careLink
            treatment.penDoseIdentifier = penDoseIdentifier
            treatment.meterReadingIdentifier = meterReadingIdentifier
            treatment.meterReadingQualifier = record.meterReadingQualifier
                ?? (meterReadingIdentifier == replaced?.meter ? replaced?.qualifier : nil)
            if let meterReadingIdentifier { meterReadingIdentifiers.insert(meterReadingIdentifier) }
            if let penDoseIdentifier { penDoseIdentifiers.insert(penDoseIdentifier) }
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
              manifest.includesSettings || payload.alertTypes?.isEmpty != false,
              payload.treatments.allSatisfy({
                  TreatmentType(rawValue: $0.treatmentType) != nil && treatmentTimeBucket($0.date) != nil
              }),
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
        // Version 1 could record a transient live-smoothed value without its inputs.
        // Restore the historical fields in those archives even if that display value differs.
        if manifest.formatVersion >= 2 {
            try payload.bgReadings.forEach(validateFinalValue)
        }
        try payload.settings?.values.forEach { _ = try $0.decoded() }
        try payload.accounts?.values.forEach { _ = try $0.decoded() }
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
        // Inspection rejects out-of-range dates. Existing local rows still need a safe fallback.
        let timestampBucket = treatmentTimeBucket(treatment.date).map(String.init) ?? String(treatment.date.timeIntervalSince1970)
        let notes = treatment.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "\(timestampBucket)|\(treatment.treatmentType)|\(treatment.value)|\(treatment.valueSecondary)|\(notes)"
    }

    private func treatmentTimeBucket(_ date: Date) -> Int64? {
        Int64(exactly: (date.timeIntervalSince1970 / 30).rounded(.towardZero))
    }

    // MARK: - User Defaults

    static func isPortableSetting(_ key: String) -> Bool {
        !accountKeys.contains(key) && !excludedSettingKeys.contains(key)
            // Both names can exist on upgraded installations.
            && !key.hasPrefix("directWatch")
            && !key.hasPrefix("g6Watch")
            && !key.hasPrefix(CGMLibre2Transmitter.gen2MinuteKeyPrefix)
            && !key.hasPrefix(UserDefaults.Key.dexcomG7PairingCode.rawValue + "-")
            && !key.hasPrefix(UserDefaults.Key.dexcomG7BluetoothSlot.rawValue + "-")
    }

    private func storedSettings(includesTreatments: Bool) throws -> [String: BackupPropertyListValue] {
        let values = persistentDefaults().filter {
            Self.isPortableSetting($0.key) && (includesTreatments || $0.key != NovoPenDoseImporter.reviewBoundariesKey)
        }
        return try values.mapValues(BackupPropertyListValue.init)
    }

    private func storedAccounts() throws -> [String: BackupPropertyListValue] {
        let gatewayKeys = BackupAccountCategory.libreCredentialGateways.keys
        let values = persistentDefaults().filter { key, value in
            guard Self.accountKeys.contains(key) else { return false }
            guard gatewayKeys.contains(key) else { return true }
            return BackupAccountCategory.isValidGatewayURL(value)
        }
        return try values.mapValues(BackupPropertyListValue.init)
    }

    private func persistentDefaults() -> [String: Any] {
        guard let identifier = Bundle.main.bundleIdentifier else { return [:] }
        return UserDefaults.standard.persistentDomain(forName: identifier) ?? [:]
    }

    private func restoreStoredValues(_ values: [String: Any]) {
        guard !values.isEmpty else { return }
        let defaults = UserDefaults.standard
        let widgetKeys: Set<String> = [
            UserDefaults.Key.bloodGlucoseUnitIsMgDl.rawValue,
            UserDefaults.Key.urgentHighMarkValue.rawValue, UserDefaults.Key.highMarkValue.rawValue,
            UserDefaults.Key.lowMarkValue.rawValue, UserDefaults.Key.urgentLowMarkValue.rawValue,
        ]
        for (key, decoded) in values {
            if key == UserDefaults.Key.loopShareType.rawValue,
               decoded as? Int != defaults.loopShareType.rawValue {
                // A restored target needs its own consent to receive smoothed readings.
                defaults.loopShareSmoothedLatestReading = false
            }
            if key == UserDefaults.Key.novoPenRegistrations.rawValue,
               let incoming = decoded as? [String: [String: String]] {
                defaults.novoPenRegistrations.merge(incoming) { _, restored in restored }
            } else {
                defaults.set(decoded, forKey: key)
            }
            // These values are already stored in the representation the widget expects.
            if widgetKeys.contains(key) {
                UserDefaults.storeInSharedUserDefaults(value: decoded, forKey: key)
            }
        }
        if values[UserDefaults.Key.novoPenPenKinds.rawValue] != nil {
            defaults.migrateLegacyNovoPenRegistrations()
        }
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
