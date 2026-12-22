//
//  BgReadingTrendTests.swift
//  xdripTests
//
//  Created by Paul Plant on 4/9/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
@testable import xdrip

final class BgReadingTrendTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var coreDataManager: CoreDataManager!

    override func setUp() {
        super.setUp()
        coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
    }

    override func tearDown() {
        coreDataManager = nil
        super.tearDown()
    }

    func testLatestReadingSmoothingReducesIsolatedSpikesAndDrops() {
        XCTAssertEqual(smoothedReading([130, 130, 130, 141]), 134.25, accuracy: 0.001)
        XCTAssertEqual(smoothedReading([130, 130, 130, 119]), 125.75, accuracy: 0.001)
        XCTAssertEqual(smoothedReading([130, 130, 130, 132]), 132)
    }

    func testLatestReadingSmoothingToleratesFiveMinuteCadenceVariation() {
        for interval in [299.0, 301.0, 330.0, 360.0] {
            XCTAssertEqual(smoothedReading([100, 100, 100, 100, 130], interval: interval, mode: .strong), 118)
            XCTAssertEqual(smoothedReading([100, 100, 100, 100, 130, 132], interval: interval, mode: .strong), 132)
            XCTAssertEqual(smoothedReading([100, 100, 100, 100, 130, 100], interval: interval, mode: .strong), 100)
        }
    }

    func testLatestReadingSmoothingPassesTrendsAndConfirmedChangesThrough() {
        XCTAssertEqual(smoothedReading([100, 110, 120, 130], mode: .strong), 130)
        XCTAssertEqual(smoothedReading([100, 102, 104, 130], mode: .strong), 130)
        XCTAssertEqual(smoothedReading([100, 98, 96, 70], mode: .strong), 70)
        XCTAssertEqual(smoothedReading([100, 102, 104, 105], mode: .strong), 105)
        XCTAssertEqual(smoothedReading([100, 110, 120, 90], mode: .strong), 102)
        XCTAssertEqual(smoothedReading([100, 90, 80, 110], mode: .strong), 98)
        XCTAssertEqual(smoothedReading(Array(repeating: 100, count: 12) + [130], interval: 60), 120)
    }

    func testLatestReadingSmoothingPassesThroughAfterADataGap() {
        let history = [0.0, 5, 10, 15, 20].map {
            LatestReadingSmoothing.Sample(date: now.addingTimeInterval($0 * 60), value: 100)
        }
        let latest = LatestReadingSmoothing.Sample(date: now.addingTimeInterval(35 * 60), value: 130)
        XCTAssertEqual(LatestReadingSmoothing.value(for: latest, previous: history, mode: .strong), 130)
    }

    func testLiveSmoothingPresetsLimitBothDirectionsAndPassSustainedChanges() {
        let expectations: [(LatestReadingSmoothing.Mode, Double, Double, Double, Double, Double)] = [
            (.off, 141, 119, 160, 100, 133),
            (.light, 136.05, 123.95, 152, 108, 132.45),
            (.medium, 134.25, 125.75, 150, 110, 132.25),
            (.strong, 132.45, 127.55, 148, 112, 132.05)
        ]
        for (mode, rise, drop, cappedRise, cappedDrop, partiallyElevated) in expectations {
            let flat = [130.0, 130, 130, 130]
            XCTAssertEqual(smoothedReading(flat + [141], mode: mode), rise, accuracy: 0.001)
            XCTAssertEqual(smoothedReading(flat + [119], mode: mode), drop, accuracy: 0.001)
            XCTAssertEqual(smoothedReading(flat + [160], mode: mode), cappedRise)
            XCTAssertEqual(smoothedReading(flat + [100], mode: mode), cappedDrop)
            XCTAssertEqual(smoothedReading(flat + [141, 142], mode: mode), 142)
            XCTAssertEqual(smoothedReading(flat + [141, 141], mode: mode), 141)
            XCTAssertEqual(smoothedReading(flat + [141, 133], mode: mode), partiallyElevated, accuracy: 0.001)
            XCTAssertEqual(smoothedReading(flat + [141, 130], mode: mode), 130)
            XCTAssertEqual(smoothedReading(flat + [119, 118], mode: mode), 118)
        }
    }

    func testSmoothingKeepsLiveAndHistoricalValuesSeparate() {
        let current = reading(value: 130, secondsAgo: 0)
        let previous = reading(value: 106, secondsAgo: 300)
        current.adjustedValue = 128
        current.smoothedValue = 120
        let oldState = LatestReadingSmoothing.liveState
        defer { LatestReadingSmoothing.liveState = oldState }
        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 122)
        previous.smoothedValue = 111

        XCTAssertEqual(current.calculatedValue, 130)
        XCTAssertEqual(current.finalValue, 122)
        XCTAssertEqual(current.historicalValue, 120)
        XCTAssertEqual(current.baselineValue, 128)
        XCTAssertTrue(current.latestSmoothingChangesDisplayedValue(unitIsMgDl: true))
        XCTAssertTrue(current.latestSmoothingChangesDisplayedValue(unitIsMgDl: false))
        XCTAssertFalse(previous.latestSmoothingChangesDisplayedValue(unitIsMgDl: true))
        XCTAssertEqual(current.unitizedDeltaString(previousBgReading: previous, showUnit: false, highGranularity: true, mgDl: true), "+11")
        let attributes = current.entity.attributesByName
        XCTAssertNil(attributes["latestSmoothedValue"])
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "latestReadingSmoothingState"))

        current.smoothedValue = nil
        let snapshots = BgReadingsAccessor(coreDataManager: coreDataManager).getLatestBgReadingSnapshots(
            limit: 2, fromDate: nil, forSensor: nil, ignoreRawData: false, ignoreCalculatedValue: false
        )
        XCTAssertEqual(snapshots.map(\.id), [current.id, previous.id])
        XCTAssertEqual(snapshots.map(\.displayedSmoothedValue), [122, 111])

        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 127.9)
        XCTAssertFalse(current.latestSmoothingChangesDisplayedValue(unitIsMgDl: true))
        XCTAssertFalse(current.latestSmoothingChangesDisplayedValue(unitIsMgDl: false))
    }

    @MainActor
    func testEncryptedGlucoseBackupRestoresWatchAndSensorHistoryWithoutActivatingSensor() async throws {
        let current = reading(value: 130, secondsAgo: 0)
        let context = coreDataManager.mainManagedObjectContext
        let sensor = Sensor(startDate: now.addingTimeInterval(-3600), nsManagedObjectContext: context)
        sensor.sensorSerialNumber = "historic sensor"
        let calibration = Calibration(
            timeStamp: now, sensor: sensor, bg: 130, rawValue: 130, adjustedRawValue: 130,
            sensorConfidence: 1, rawTimeStamp: now, slope: 1, intercept: 0, distanceFromEstimate: 0,
            estimateRawAtTimeOfCalibration: 130, slopeConfidence: 1, deviceName: nil, nsManagedObjectContext: context
        )
        current.sensor = sensor
        current.calibration = calibration
        _ = SensorNoiseSample(
            timeStamp: now,
            measurement: SensorNoiseMeasurement(shortTermNoise: 2, longTermNoise: 3, shortTermCoverage: 1,
                                                longTermCoverage: 1, state: .low, latestReadingAt: now),
            sensor: sensor, nsManagedObjectContext: context
        )
        current.smoothedValue = 120
        current.watchAdjustedValue = 128
        current.usesWatchCollectedAdjustment = true
        current.valueIsFromWatch = true
        current.watchReceivedAt = now.addingTimeInterval(30)
        current.watchCollectedAt = now
        current.watchCollectedLive = true
        current.phoneCollectedLive = false
        current.watchNightscoutOwned = true
        current.watchDexcomShareOwned = true

        let oldState = LatestReadingSmoothing.liveState
        defer { LatestReadingSmoothing.liveState = oldState }
        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 122)
        XCTAssertTrue(coreDataManager.saveChangesSynchronously())

        let service = BackupService(coreDataManager: coreDataManager)
        let archive = try await service.createBackup(options: BackupOptions(
            includesSettings: false, includesAccounts: false, includesBgReadings: true, includesTreatments: false,
            passphrase: "backup-test"
        ))
        defer { try? FileManager.default.removeItem(at: archive.url.deletingLastPathComponent()) }
        XCTAssertTrue(try service.backupRequiresPassphrase(at: archive.url))
        XCTAssertThrowsError(try service.inspectBackup(at: archive.url, passphrase: "wrong"))
        let inspection = try service.inspectBackup(at: archive.url, passphrase: "backup-test")
        XCTAssertEqual(inspection.payload.bgReadings.first?.finalValue, 120)

        let destination = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let destinationContext = destination.mainManagedObjectContext
        let active = Sensor(startDate: now, nsManagedObjectContext: destinationContext)
        XCTAssertTrue(destination.saveChangesSynchronously())
        let importer = BackupService(coreDataManager: destination)
        for mode in [BackupMergeMode.ignore, .keepCurrent, .fillGaps, .replaceRange] {
            _ = try await importer.restore(inspection: inspection, mode: mode,
                                           restoresSettings: false, restoredAccountCategories: [])
            XCTAssertEqual(SensorsAccessor(coreDataManager: destination).fetchActiveSensor()?.id, active.id)
            XCTAssertEqual(try destinationContext.count(for: Sensor.fetchRequest()), mode == .ignore ? 1 : 2)
            XCTAssertEqual(try destinationContext.count(for: Calibration.fetchRequest()), mode == .ignore ? 0 : 1)
            XCTAssertEqual(try destinationContext.count(for: SensorNoiseSample.fetchRequest()), mode == .ignore ? 0 : 1)
        }
        let restored = try XCTUnwrap(destinationContext.fetch(BgReading.fetchRequest()).first)
        XCTAssertEqual(restored.sensor?.sensorSerialNumber, "historic sensor")
        XCTAssertNotNil(restored.sensor?.endDate)
        XCTAssertEqual(restored.calibration?.id, calibration.id)
        XCTAssertEqual(restored.sensor?.noiseSamples?.count, 1)
        XCTAssertEqual(restored.historicalValue, 120)
        XCTAssertEqual(restored.watchAdjustedValue?.doubleValue, 128)
        XCTAssertEqual(restored.usesWatchCollectedAdjustment?.boolValue, true)
        XCTAssertTrue(restored.valueIsFromWatch)
        XCTAssertTrue(restored.watchNightscoutOwned)
        XCTAssertTrue(restored.watchDexcomShareOwned)
        XCTAssertEqual(restored.watchCollectedLive?.boolValue, true)
        XCTAssertEqual(restored.phoneCollectedLive?.boolValue, false)
        XCTAssertEqual(restored.watchReceivedAt, current.watchReceivedAt)
        XCTAssertEqual(restored.watchCollectedAt, current.watchCollectedAt)
    }

    @MainActor
    func testVersionOneBackupRestoresWithMissingFieldsAndLiveOnlyDisplayValue() async throws {
        _ = reading(value: 130, secondsAgo: 0)
        XCTAssertTrue(coreDataManager.saveChangesSynchronously())
        let service = BackupService(coreDataManager: coreDataManager)
        let archive = try await service.createBackup(options: BackupOptions(includesTreatments: false))
        defer { try? FileManager.default.removeItem(at: archive.url.deletingLastPathComponent()) }

        var archiveData = try Data(contentsOf: archive.url)
        let header = archiveData.prefix(10)
        let json = try (Data(archiveData.dropFirst(10)) as NSData).decompressed(using: .lzfse)
        var payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: json as Data) as? [String: Any])
        payload.removeValue(forKey: "sensorHistory")
        payload.removeValue(forKey: "batteryHistory")
        payload.removeValue(forKey: "alertTypes")
        payload["settings"] = [:]
        var manifest = try XCTUnwrap(payload["manifest"] as? [String: Any])
        manifest["formatVersion"] = 1
        payload["manifest"] = manifest
        var readings = try XCTUnwrap(payload["bgReadings"] as? [[String: Any]])
        readings[0]["finalValue"] = 122
        payload["bgReadings"] = readings
        let legacyJSON = try JSONSerialization.data(withJSONObject: payload)
        archiveData = Data(header)
        archiveData.append(try (legacyJSON as NSData).compressed(using: .lzfse) as Data)
        try archiveData.write(to: archive.url, options: .atomic)

        let inspection = try service.inspectBackup(at: archive.url)
        let destination = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        _ = AlertType(enabled: true, name: "Keep alarm", overrideMute: false, snooze: true, snoozePeriod: 30,
                      vibrate: true, soundName: nil, alertEntries: nil, nsManagedObjectContext: destination.mainManagedObjectContext)
        XCTAssertTrue(destination.saveChangesSynchronously())
        _ = try await BackupService(coreDataManager: destination).restore(
            inspection: inspection, mode: .replaceRange, restoresSettings: true, restoredAccountCategories: []
        )
        let restored = try XCTUnwrap(destination.mainManagedObjectContext.fetch(BgReading.fetchRequest()).first)
        XCTAssertEqual(restored.historicalValue, 130)
        XCTAssertFalse(restored.valueIsFromWatch)
        XCTAssertNil(restored.watchCollectedLive)

        restored.valueIsFromWatch = true
        restored.watchCollectedLive = true
        let active = Sensor(startDate: now, nsManagedObjectContext: destination.mainManagedObjectContext)
        restored.sensor = active
        XCTAssertTrue(destination.saveChangesSynchronously())
        _ = try await BackupService(coreDataManager: destination).restore(
            inspection: inspection, mode: .replaceRange, restoresSettings: true, restoredAccountCategories: []
        )
        XCTAssertTrue(restored.valueIsFromWatch)
        XCTAssertEqual(restored.watchCollectedLive?.boolValue, true)
        XCTAssertEqual(restored.sensor?.id, active.id)
        XCTAssertEqual(try destination.mainManagedObjectContext.fetch(AlertType.fetchRequest()).map(\.name), ["Keep alarm"])
    }

    func testGlucoseAlertsEvaluateTheDisplayedReading() {
        let current = reading(value: 70, secondsAgo: 0)
        let previous = reading(value: 100, secondsAgo: 300)
        let context = coreDataManager.mainManagedObjectContext
        let alertType = AlertType(enabled: true, name: "Smoothing test", overrideMute: false, snooze: false,
                                  snoozePeriod: 0, vibrate: false, soundName: nil, alertEntries: nil,
                                  nsManagedObjectContext: context)
        let low = AlertEntry(isDisabled: false, value: 75, triggerValue: 0, alertKind: .low, start: 0,
                             alertType: alertType, nsManagedObjectContext: context)
        let fastDrop = AlertEntry(isDisabled: false, value: 26, triggerValue: 90, alertKind: .fastdrop,
                                  start: 0, alertType: alertType, nsManagedObjectContext: context)

        let oldState = LatestReadingSmoothing.liveState
        defer { LatestReadingSmoothing.liveState = oldState }
        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 78)
        XCTAssertFalse(AlertKind.low.alertNeeded(currentAlertEntry: low, nextAlertEntry: nil, lastBgReading: current,
                                                previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)
        XCTAssertFalse(AlertKind.fastdrop.alertNeeded(currentAlertEntry: fastDrop, nextAlertEntry: nil, lastBgReading: current,
                                                     previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)

        LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: 72)
        XCTAssertTrue(AlertKind.low.alertNeeded(currentAlertEntry: low, nextAlertEntry: nil, lastBgReading: current,
                                               previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)
        XCTAssertTrue(AlertKind.fastdrop.alertNeeded(currentAlertEntry: fastDrop, nextAlertEntry: nil, lastBgReading: current,
                                                    previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded)
        XCTAssertEqual(current.calculatedValue, 70)
    }

    func testFastChangeAlertsAndLiveTrendUseThePreviousChartPoint() {
        let context = coreDataManager.mainManagedObjectContext
        let oldState = LatestReadingSmoothing.liveState
        defer { LatestReadingSmoothing.liveState = oldState }
        let alertType = AlertType(enabled: true, name: "Smoothing test", overrideMute: false, snooze: false,
                                  snoozePeriod: 0, vibrate: false, soundName: nil, alertEntries: nil,
                                  nsManagedObjectContext: context)
        let cases: [(AlertKind, Double, Double, Double, Int, String, String)] = [
            (.fastrise, 121, 104, 113, 110, "+8", "↗"),
            (.fastdrop, 119, 136, 127, 130, "-8", "↘")
        ]
        for (kind, latest, prior, plottedPrior, trigger, delta, arrow) in cases {
            let current = reading(value: latest, secondsAgo: 0)
            let previous = reading(value: prior, secondsAgo: 288)
            previous.smoothedValue = NSNumber(value: plottedPrior)
            LatestReadingSmoothing.liveState = .init(readingID: current.id, smoothedValue: nil)
            (current.calculatedValueSlope, current.hideSlope) = current.calculateSlope(lastBgReading: previous)
            XCTAssertEqual(current.unitizedDeltaString(previousBgReading: previous, showUnit: false, highGranularity: true, mgDl: true), delta)
            XCTAssertEqual(current.slopeArrow(), arrow)

            for threshold in [7, 12] {
                let entry = AlertEntry(isDisabled: false, value: threshold, triggerValue: trigger, alertKind: kind,
                                       start: 0, alertType: alertType, nsManagedObjectContext: context)
                XCTAssertEqual(kind.alertNeeded(currentAlertEntry: entry, nextAlertEntry: nil, lastBgReading: current,
                                                previous, lastCalibration: nil, transmitterBatteryInfo: nil).alertNeeded, threshold == 7)
            }
        }
    }

    private func smoothedReading(_ values: [Double], interval: TimeInterval = 300, mode: LatestReadingSmoothing.Mode = .medium) -> Double {
        let samples = values.enumerated().map {
            LatestReadingSmoothing.Sample(date: now.addingTimeInterval(Double($0.offset) * interval), value: $0.element)
        }
        return LatestReadingSmoothing.value(for: samples[samples.count - 1], previous: Array(samples.dropLast()), mode: mode)
    }

    func testVeryRecentReadingUsesOlderTrendReading() {
        let current = reading(value: 101, secondsAgo: 0)
        let outOfTurnReading = reading(value: 98, secondsAgo: 20)
        let trendReading = reading(value: 97, secondsAgo: 5 * 60)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [outOfTurnReading, trendReading])
        current.calculatedValueSlope = slope
        current.hideSlope = hideSlope

        XCTAssertFalse(hideSlope)
        XCTAssertEqual(slope * 60_000, 0.8, accuracy: 0.001)
        XCTAssertEqual(current.slopeArrow(), "→")
    }

    func testTrendIsHiddenWhenOnlyVeryRecentReadingExists() {
        let current = reading(value: 101, secondsAgo: 0)
        let outOfTurnReading = reading(value: 98, secondsAgo: 20)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [outOfTurnReading])

        XCTAssertEqual(slope, 0)
        XCTAssertTrue(hideSlope)
    }

    func testNearestReadingWithEnoughElapsedTimeIsUsed() {
        let current = reading(value: 101, secondsAgo: 0)
        let olderReading = reading(value: 91, secondsAgo: 10 * 60)
        let nearestTrendReading = reading(value: 97, secondsAgo: 5 * 60)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [olderReading, nearestTrendReading])

        XCTAssertFalse(hideSlope)
        XCTAssertEqual(slope * 60_000, 0.8, accuracy: 0.001)
    }

    func testTrendIsHiddenAcrossLongReadingGap() {
        let current = reading(value: 101, secondsAgo: 0)
        let oldReading = reading(value: 97, secondsAgo: 22 * 60)

        let (slope, hideSlope) = current.calculateSlope(lastBgReadings: [oldReading])

        XCTAssertEqual(slope, 0)
        XCTAssertTrue(hideSlope)
    }

    private func reading(value: Double, secondsAgo: TimeInterval) -> BgReading {
        let bgReading = BgReading(timeStamp: now.addingTimeInterval(-secondsAgo), sensor: nil, calibration: nil, rawData: value, deviceName: nil, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)
        bgReading.calculatedValue = value
        return bgReading
    }
}

final class BgReadingDownstreamPolicyTests: XCTestCase {
    func testFirstAndNewerVisibleReadingsEnterDownstreamProcessing() {
        let first = Date(timeIntervalSince1970: 2_000_000_000)
        let next = first.addingTimeInterval(5 * 60)

        XCTAssertTrue(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: nil,
            currentVisibleReadingTimeStamp: first
        ))
        XCTAssertTrue(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: first,
            currentVisibleReadingTimeStamp: next
        ))
    }

    func testUnchangedOrHistoricalVisibleReadingDoesNotEnterDownstreamProcessing() {
        let current = Date(timeIntervalSince1970: 2_000_000_000)

        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: current,
            currentVisibleReadingTimeStamp: current
        ))
        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: current,
            currentVisibleReadingTimeStamp: current.addingTimeInterval(-5 * 60)
        ))
        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: current,
            currentVisibleReadingTimeStamp: nil
        ))
    }

    func testManualPostProcessingGateRemainsUnrestricted() {
        XCTAssertTrue(BgPostProcessingDownstreamGate.unrestricted.shouldProcess(currentVisibleReadingTimeStamp: nil))
    }

    func testSuppressedMinuteReadingsDoNotEnterDownstreamProcessing() {
        let coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let accessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        let firstTimeStamp = Date().addingTimeInterval(-6 * 60)
        let first = reading(timeStamp: firstTimeStamp, value: 100, coreDataManager: coreDataManager)
        coreDataManager.saveChanges()

        let previousVisibleTimeStamp = accessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4).first?.timeStamp
        XCTAssertEqual(previousVisibleTimeStamp, first.timeStamp)

        for minute in 1..<5 {
            let suppressed = reading(
                timeStamp: firstTimeStamp.addingTimeInterval(Double(minute) * 60),
                value: 100,
                coreDataManager: coreDataManager
            )
            suppressed.isSuppressedByFiveMinuteCadence = true
        }
        coreDataManager.saveChanges()

        let visibleTimeStampAfterSuppressedReading = accessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4).first?.timeStamp
        XCTAssertEqual(visibleTimeStampAfterSuppressedReading, first.timeStamp)
        XCTAssertFalse(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: previousVisibleTimeStamp,
            currentVisibleReadingTimeStamp: visibleTimeStampAfterSuppressedReading
        ))

        let nextVisible = reading(timeStamp: firstTimeStamp.addingTimeInterval(5 * 60), value: 100, coreDataManager: coreDataManager)
        coreDataManager.saveChanges()

        let visibleTimeStampAfterNextVisibleReading = accessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4).first?.timeStamp
        XCTAssertEqual(visibleTimeStampAfterNextVisibleReading, nextVisible.timeStamp)
        XCTAssertTrue(BgReadingDownstreamPolicy.shouldProcess(
            previousVisibleReadingTimeStamp: previousVisibleTimeStamp,
            currentVisibleReadingTimeStamp: visibleTimeStampAfterNextVisibleReading
        ))
    }

    private func reading(timeStamp: Date, value: Double, coreDataManager: CoreDataManager) -> BgReading {
        let reading = BgReading(
            timeStamp: timeStamp,
            sensor: nil,
            calibration: nil,
            rawData: value,
            deviceName: "downstream policy test",
            nsManagedObjectContext: coreDataManager.mainManagedObjectContext
        )
        reading.calculatedValue = value
        return reading
    }
}
