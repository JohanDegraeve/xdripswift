//
//  BackupModels.swift
//  xdrip
//
//  Created by Paul Plant on 13/7/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation

// Defines the archive contract shared by backup creation, inspection and restore.

// MARK: - Backup Options

enum BackupMergeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case keepCurrent
    case fillGaps
    case replaceRange
    case ignore

    var id: String { rawValue }
}

enum BackupAccountCategory: String, CaseIterable, Hashable, Identifiable, Sendable {
    case nightscout
    case dexcomShare
    case libreLinkUp
    case libreCredentialGateways
    case medtrumEasyView
    case careLink
    case m5Stack

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nightscout: "Nightscout"
        case .dexcomShare: "Dexcom Share"
        case .libreLinkUp: "LibreLinkUp"
        case .libreCredentialGateways: Texts_SettingsView.backupLibreCredentialURLs
        case .medtrumEasyView: "Medtrum EasyView"
        case .careLink: "CareLink"
        case .m5Stack: "M5Stack Connections"
        }
    }

    var keys: Set<String> {
        switch self {
        case .nightscout:
            [
                UserDefaults.Key.nightscoutUrl.rawValue,
                UserDefaults.Key.nightscoutAPIKey.rawValue,
                UserDefaults.Key.nightscoutToken.rawValue,
                UserDefaults.Key.nightscoutPort.rawValue,
            ]
        case .dexcomShare:
            [
                UserDefaults.Key.dexcomShareAccountName.rawValue,
                UserDefaults.Key.dexcomSharePassword.rawValue,
                UserDefaults.Key.dexcomShareUploadSerialNumber.rawValue,
                UserDefaults.Key.useUSDexcomShareurl.rawValue,
                UserDefaults.Key.dexcomShareRegion.rawValue,
            ]
        case .libreLinkUp:
            [
                UserDefaults.Key.libreLinkUpEmail.rawValue,
                UserDefaults.Key.libreLinkUpPassword.rawValue,
                UserDefaults.Key.libreLinkUpRegion.rawValue,
            ]
        case .libreCredentialGateways:
            [LibreCredentialFamily.libre3.fallbackURLKey, LibreCredentialFamily.libre2Gen2.fallbackURLKey]
        case .medtrumEasyView:
            [
                UserDefaults.Key.medtrumEasyViewEmail.rawValue,
                UserDefaults.Key.medtrumEasyViewPassword.rawValue,
                UserDefaults.Key.medtrumEasyViewSelectedPatientUid.rawValue,
            ]
        case .careLink:
            [
                UserDefaults.Key.careLinkUsername.rawValue,
                UserDefaults.Key.careLinkPassword.rawValue,
                UserDefaults.Key.careLinkRegion.rawValue,
                UserDefaults.Key.careLinkSelectedPatientID.rawValue,
            ]
        case .m5Stack:
            [
                UserDefaults.Key.m5StackBlePassword.rawValue,
            ]
        }
    }

    // A category is offered for restore only when the backup contains its identifying connection value.
    var availabilityKeys: Set<String> {
        switch self {
        case .nightscout:
            [UserDefaults.Key.nightscoutUrl.rawValue]
        case .dexcomShare:
            [UserDefaults.Key.dexcomShareAccountName.rawValue]
        case .libreLinkUp:
            [UserDefaults.Key.libreLinkUpEmail.rawValue]
        case .libreCredentialGateways:
            keys
        case .medtrumEasyView:
            [UserDefaults.Key.medtrumEasyViewEmail.rawValue]
        case .careLink:
            [UserDefaults.Key.careLinkUsername.rawValue]
        case .m5Stack:
            [UserDefaults.Key.m5StackBlePassword.rawValue]
        }
    }

    static var allKeys: Set<String> {
        allCases.reduce(into: []) { $0.formUnion($1.keys) }
    }

    static func isValidGatewayURL(_ value: Any?) -> Bool {
        guard let url = value as? String else { return false }
        return (try? LibreCredentialDownload.fallbackURL(url)) != nil
    }
}

struct BackupOptions: Sendable {
    var includesSettings = true
    var includesAccounts = false
    var includesBgReadings = true
    var includesTreatments = true
    var passphrase: String?
}

// MARK: - Archive Metadata

struct BackupManifest: Codable, Sendable {
    // Increment this when the archive contract changes incompatibly.
    static let currentFormatVersion = 2

    let format: String
    let formatVersion: Int
    let createdAt: Date
    let appVersion: String
    let appBuild: String
    let bgReadingCount: Int
    let treatmentCount: Int
    let deviceStatusCount: Int?
    let profileCount: Int?
    let firstBgReadingDate: Date?
    let lastBgReadingDate: Date?
    let firstTreatmentDate: Date?
    let firstDeviceStatusDate: Date?
    let firstProfileDate: Date?
    let includesSettings: Bool
    let includesAccounts: Bool
    let isPasswordProtected: Bool
}

struct CreatedBackup: Sendable {
    let url: URL
    let manifest: BackupManifest
}

struct BackupPayload: Codable, Sendable {
    let manifest: BackupManifest
    let settings: [String: BackupPropertyListValue]?
    let accounts: [String: BackupPropertyListValue]?
    let alertTypes: [BackupAlertType]?
    let bgReadings: [BackupBgReading]
    let treatments: [BackupTreatment]
    let deviceStatuses: [BackupNightscoutDeviceStatus]?
    let profiles: [BackupNightscoutProfile]?
    // History added after the original archive format is optional.
    var batteryHistory: [BackupBatteryHistorySample]? = nil
    var careLinkPatientAliases: [String: String]? = nil
    var sensorHistory: [BackupSensor]? = nil
}

// MARK: - Settings and Alerts

struct BackupAlertType: Codable, Sendable {
    let enabled: Bool
    let name: String
    let overrideMute: Bool
    let snooze: Bool
    let snoozePeriod: Int16
    let soundName: String?
    let vibrate: Bool
    let entries: [BackupAlertEntry]
    // Older backups did not store sound repetition.
    var repeatSound: Bool? = nil
}

struct BackupAlertEntry: Codable, Sendable {
    let alertKind: Int16
    let isDisabled: Bool
    let start: Int16
    let triggerValue: Int16
    let value: Int16
}

struct BackupPropertyListValue: Codable, Sendable {
    let data: Data

    init(_ value: Any) throws {
        data = try PropertyListSerialization.data(
            fromPropertyList: value,
            format: .binary,
            options: 0
        )
    }

    func decoded() throws -> Any {
        try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    }
}

struct BackupEncryptedData: Codable, Sendable {
    let salt: Data
    let iv: Data
    let ciphertextAndTag: Data
    let iterations: Int
}

// MARK: - Core Data Records

struct BackupBgReading: Codable, Sendable {
    let id: String
    let timeStamp: Date
    let a: Double
    let adjustedValue: Double?
    let ageAdjustedRawValue: Double
    let backfilledAt: Date?
    let b: Double
    let c: Double
    let calculatedValue: Double
    let calculatedValueSlope: Double
    let calibrationFlag: Bool
    let deviceName: String?
    // finalValue is retained for validation because Core Data derives it from the stored value fields.
    let finalValue: Double
    let hideSlope: Bool
    let isSuppressedByFiveMinuteCadence: Bool
    let ra: Double
    let rawData: Double
    let rb: Double
    let rc: Double
    let smoothedValue: Double?
    var sensorID: String? = nil
    var calibrationID: String? = nil
    var valueIsFromWatch: Bool? = nil
    var watchReceivedAt: Date? = nil
    var watchCollectedAt: Date? = nil
    var phoneCollectedLive: Bool? = nil
    var watchCollectedLive: Bool? = nil
    var watchAdjustedValue: Double? = nil
    var usesWatchCollectedAdjustment: Bool? = nil
    var watchNightscoutOwned: Bool? = nil
    var watchDexcomShareOwned: Bool? = nil
}

struct BackupSensor: Codable, Sendable {
    let id: String
    let startDate: Date
    let endDate: Date?
    let uploadedToNS: Bool
    let sensorSerialNumber: String?
    let sensorLabelCode: String?
    let sensorLotNumber: String?
    let requestedSensorCode: String?
    let sensorCalibrationModeRaw: Int16
    let sensorSessionOriginRaw: Int16
    let longTermNoise: Double?
    let longTermNoiseCoverage: Double
    let shortTermNoise: Double?
    let shortTermNoiseCoverage: Double
    let noiseAlgorithmVersion: Int16
    let noiseHistoryIsComplete: Bool
    let noiseLatestReadingAt: Date?
    let noiseStateRaw: Int16
    let noiseUpdatedAt: Date?
    let calibrations: [BackupCalibration]
    let noiseSamples: [BackupSensorNoiseSample]
}

struct BackupCalibration: Codable, Sendable {
    let id: String
    let timeStamp: Date
    let rawTimeStamp: Date?
    let adjustedRawValue: Double
    let bg: Double
    let distanceFromEstimate: Double
    let estimateRawAtTimeOfCalibration: Double
    let intercept: Double
    let possibleBad: Bool
    let rawValue: Double
    let sensorConfidence: Double
    let slope: Double
    let slopeConfidence: Double
    let deviceName: String?
    let sentToTransmitter: Bool
    let acceptedByTransmitter: Bool
}

struct BackupSensorNoiseSample: Codable, Sendable {
    let id: String
    let timeStamp: Date
    let longTermNoise: Double?
    let shortTermNoise: Double?
    let stateRaw: Int16
}

struct BackupTreatment: Codable, Sendable {
    let careLinkSourceIdentifier: String?
    let penDoseIdentifier: String?
    var meterReadingIdentifier: String? = nil
    var meterReadingQualifier: String? = nil
    let date: Date
    let enteredBy: String?
    let id: String
    let nightscoutEventType: String?
    let notes: String?
    let treatmentDeleted: Bool
    let treatmentType: Int16
    let uploaded: Bool
    let value: Double
    let valueSecondary: Double
}

// The address preserves history without restoring a Bluetooth connection.
struct BackupBatteryHistorySample: Codable, Sendable {
    let id: String
    let peripheralAddress: String
    let observedAt: Date
    let measurementKindRaw: Int16
    let producerKindRaw: Int16
    let percentage: Int?
    let batteryStatusRaw: Int?
    let dexcomFamilyRaw: Int?
    let resistanceRaw: Int?
    let runtimeRaw: Int?
    let temperatureRaw: Int?
    let voltageARaw: Int?
    let voltageBRaw: Int?
    let utcHourBucketStart: Date?
}

struct BackupNightscoutDeviceStatus: Codable, Sendable {
    let id: String
    let createdAt: Date
    let updatedDate: Date
    let lastCheckedDate: Date
    let lastLoopDate: Date
    let timestamp: Date?
    let device: String?
    let appVersion: String?
    let activeProfile: String?
    let iob: Double?
    let cob: Double?
    let eventualBG: Double?
    let currentTarget: Double?
    let isf: Double?
    let insulinReq: Double?
    let bolusVolume: Double?
    let rate: Double?
    let duration: Int?
    let reason: String?
    let sensitivityRatio: Double?
    let tdd: Double?
    let error: String?
    let overrideActive: Bool?
    let overrideName: String?
    let overrideMinValue: Double?
    let overrideMaxValue: Double?
    let overrideMultiplier: Double?
    let pumpBatteryPercent: Int?
    let pumpReservoir: Double?
    let pumpIsBolusing: Bool?
    let pumpIsSuspended: Bool?
    let pumpStatus: String?
    let pumpStatusTimestamp: Date?
    let pumpManufacturer: String?
    let pumpModel: String?
    let uploaderBatteryPercent: Int?
    let uploaderIsCharging: Bool?
}

struct BackupNightscoutProfile: Codable, Sendable {
    let id: String
    let startDate: Date
    let createdAt: Date
    let updatedDate: Date
    let lastCheckedDate: Date
    let profileName: String?
    let enteredBy: String?
    let timezone: String?
    let dia: Double?
    let isMgDl: Bool?
    let schedules: [BackupNightscoutProfileSchedule]
}

struct BackupNightscoutProfileSchedule: Codable, Sendable {
    let kind: Int16
    let timeAsSecondsFromMidnight: Int32
    let value: Double
}

struct BackupInspection: Sendable {
    let payload: BackupPayload
    let restorableAccounts: [String: BackupPropertyListValue]
    let availableAccountCategories: Set<BackupAccountCategory>

    init(payload: BackupPayload) {
        self.payload = payload
        guard payload.manifest.isPasswordProtected else {
            restorableAccounts = [:]
            availableAccountCategories = []
            return
        }

        var values = payload.accounts ?? [:]
        for key in BackupAccountCategory.libreCredentialGateways.keys {
            // Older encrypted archives could have stored these URLs with app settings.
            guard let value = values[key] ?? payload.settings?[key],
                  BackupAccountCategory.isValidGatewayURL(try? value.decoded()) else {
                values.removeValue(forKey: key)
                continue
            }
            values[key] = value
        }
        restorableAccounts = values
        availableAccountCategories = Set(BackupAccountCategory.allCases.filter {
            !$0.availabilityKeys.isDisjoint(with: values.keys)
        })
    }
}

// MARK: - Restore Result

enum BackupAccountRestoreStatus: Equatable, Sendable {
    case restored
    case notRestored
    case unavailable
}

struct BackupRestoreResult: Sendable {
    let bgReadingsAdded: Int
    let bgReadingsSkipped: Int
    let firstBgReadingAppliedAt: Date?
    let treatmentsAdded: Int
    let treatmentsSkipped: Int
    let deviceStatusesAdded: Int
    let deviceStatusesSkipped: Int
    let profilesAdded: Int
    let profilesSkipped: Int
    let settingsRestored: Int
    let accountsRestored: Int
    let accountStatuses: [BackupAccountCategory: BackupAccountRestoreStatus]
}

// MARK: - Errors

enum BackupError: LocalizedError {
    case invalidFile
    case unsupportedVersion(Int)
    case incorrectPassphrase
    case missingPassphrase
    case finalValueMismatch(String)

    var errorDescription: String? {
        switch self {
        case .invalidFile:
            Texts_SettingsView.backupErrorInvalidFile
        case let .unsupportedVersion(version):
            Texts_SettingsView.backupErrorUnsupportedVersion(version)
        case .incorrectPassphrase:
            Texts_SettingsView.backupErrorIncorrectPassword
        case .missingPassphrase:
            Texts_SettingsView.backupErrorMissingPassword
        case let .finalValueMismatch(id):
            Texts_SettingsView.backupErrorFinalValueMismatch(id)
        }
    }

    /// Returns a support-safe error without including record identifiers or archive contents.
    var traceDescription: String {
        switch self {
        case .invalidFile: "invalid backup file"
        case let .unsupportedVersion(version): "unsupported backup format version \(version)"
        case .incorrectPassphrase: "incorrect password or damaged encrypted backup"
        case .missingPassphrase: "missing backup password"
        case .finalValueMismatch: "BG reading final value validation failed"
        }
    }
}
