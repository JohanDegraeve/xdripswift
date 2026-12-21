import XCTest
import CoreData
import SwiftUI
@testable import xdrip

final class GlucoseAdjustmentTests: XCTestCase {
    @MainActor
    func testOpeningGlucoseAdjustmentsBuildsTheNavigationContent() throws {
        try withManager { manager, core, _ in
            let view = BgAdjustmentsView(bgReadingsAccessor: BgReadingsAccessor(coreDataManager: core),
                                         treatmentEntryAccessor: TreatmentEntryAccessor(coreDataManager: core),
                                         bgPostProcessingManager: manager)
            let host = UIHostingController(rootView: view)
            let size = host.sizeThatFits(in: CGSize(width: 390, height: 780))
            XCTAssertGreaterThan(size.height, 0)
        }
    }

    func testOffsetWarningAndLimitBoundariesInBothDirections() {
        for sign in [-1.0, 1.0] {
            XCTAssertFalse(ConstantsBgAdjustment.offsetNeedsWarning(sign * 30))
            XCTAssertTrue(ConstantsBgAdjustment.offsetNeedsWarning(sign * 30.1))
            XCTAssertTrue(ConstantsBgAdjustment.isValidOffset(sign * 50))
            XCTAssertFalse(ConstantsBgAdjustment.isValidOffset(sign * 50.1))
        }
        XCTAssertFalse(ConstantsBgAdjustment.isValidOffset(.nan))
        XCTAssertFalse(ConstantsBgAdjustment.isValidOffset(.infinity))
        XCTAssertFalse(ConstantsBgAdjustment.isValidOffset(-.infinity))
    }

    func testOffsetLimitsUseMgDlAfterMmolConversion() {
        XCTAssertFalse(ConstantsBgAdjustment.offsetNeedsWarning(1.6.mmolToMgdl()))
        XCTAssertTrue(ConstantsBgAdjustment.offsetNeedsWarning(1.7.mmolToMgdl()))
        XCTAssertTrue(ConstantsBgAdjustment.isValidOffset(2.7.mmolToMgdl()))
        XCTAssertFalse(ConstantsBgAdjustment.isValidOffset(2.8.mmolToMgdl()))
    }

    func testCurveDefaultsToDisabledWithoutMigration() throws {
        let name = "GlucoseAdjustmentTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.enableAdjustment = true
        XCTAssertTrue(defaults.enableGlucoseAdjustment)
        XCTAssertFalse(defaults.enableCurveAdjustment)
        XCTAssertNil(defaults.object(forKey: UserDefaults.Key.enableCurveAdjustment.rawValue))
    }

    func testSavitzkyGolayIsTheDefaultAndUsesTheHampelFilter() throws {
        let name = "GlucoseAdjustmentTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertEqual(BgSmoothingAlgorithm.allCases, [.savitzkyGolay, .exponential, .kalman, .loess])
        XCTAssertEqual(defaults.bgSmoothingAlgorithm, .savitzkyGolay)
        XCTAssertTrue(defaults.bgSmoothingAlgorithm.plugin is HampelSavitzkyGolayBgSmoothing)

        let key = UserDefaults.Key.bgSmoothingAlgorithm.rawValue
        defaults.set("hampelSavitzkyGolay", forKey: key)
        defaults.migrateLegacySmoothingAlgorithm()
        XCTAssertEqual(defaults.string(forKey: key), "savitzkyGolay")
        defaults.migrateLegacySmoothingAlgorithm()
        XCTAssertEqual(defaults.bgSmoothingAlgorithm, .savitzkyGolay)

        defaults.bgSmoothingAlgorithm = .kalman
        defaults.migrateLegacySmoothingAlgorithm()
        XCTAssertEqual(defaults.bgSmoothingAlgorithm, .kalman)
    }

    @MainActor
    func testInvalidOffsetRejectsTheWholeApplyBeforeChangingState() throws {
        try withManager { manager, core, start in
            XCTAssertTrue(apply(manager, at: start, offset: 24))
            let originalID = manager.latestActiveBgAdjustment()?.id
            for offset in [50.1, -50.1, .nan, .infinity] {
                XCTAssertFalse(apply(manager, at: start, offset: offset, smoothing: true))
                XCTAssertEqual(manager.latestActiveBgAdjustment()?.id, originalID)
                XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, 24)
                XCTAssertFalse(UserDefaults.standard.enableSmoothing)
                XCTAssertEqual(UserDefaults.standard.postProcessingApplyFromTimeStamp, start)
            }
            XCTAssertEqual(try core.mainManagedObjectContext.count(for: BgAdjustment.fetchRequest()), 1)
        }
    }

    @MainActor
    func testOffsetAndCurveCanBeAppliedIndependently() throws {
        try withManager { manager, _, start in
            XCTAssertTrue(apply(manager, at: start, offset: 80, slope: 1.2, glucose: false, curve: true))
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, 0)
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.slope, 1.2)
            XCTAssertFalse(UserDefaults.standard.enableGlucoseAdjustment)
            XCTAssertTrue(UserDefaults.standard.enableCurveAdjustment)
            XCTAssertTrue(UserDefaults.standard.enableAdjustment)

            XCTAssertTrue(apply(manager, at: start, offset: -50, slope: 1.7))
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, -50)
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.slope, 1)
            XCTAssertTrue(UserDefaults.standard.enableGlucoseAdjustment)
            XCTAssertFalse(UserDefaults.standard.enableCurveAdjustment)

            XCTAssertTrue(apply(manager, at: start, offset: 50, slope: 1.2, curve: true))
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, 50)
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.slope, 1.2)

            XCTAssertTrue(apply(manager, at: start, offset: 80, glucose: false, smoothing: true))
            XCTAssertFalse(UserDefaults.standard.enableAdjustment)
            XCTAssertFalse(UserDefaults.standard.enableCurveAdjustment)
            XCTAssertTrue(UserDefaults.standard.enableSmoothing)
        }
    }

    @MainActor
    func testRepeatedApplyDoesNotAccumulateOffsets() throws {
        try withManager { manager, core, start in
            let reading = BgReading(timeStamp: start, sensor: SensorsAccessor(coreDataManager: core).fetchActiveSensor(), calibration: nil, rawData: 112, deviceName: nil, nsManagedObjectContext: core.mainManagedObjectContext)
            reading.calculatedValue = 112
            XCTAssertTrue(core.saveChangesSynchronously())
            for _ in 0..<2 {
                XCTAssertTrue(apply(manager, at: start, offset: 24))
                XCTAssertEqual(reading.calculatedValue, 112)
                XCTAssertEqual(reading.adjustedValue?.doubleValue, 136)
            }
        }
    }

    @MainActor
    func testNativeLibre2KeepsItsAdjustmentThroughWatchHandoffAndReturn() throws {
        var handoff: DirectWatchSettings.SingleLinkHandoff?
        try withManager(readSavedWatchCollectionHandover: { handoff }) { manager, core, start in
            UserDefaults.standard.cgmTransmitterTypeAsString = CGMTransmitterType.Libre2.rawValue
            let sensor = try XCTUnwrap(SensorsAccessor(coreDataManager: core).fetchActiveSensor())
            let address = UUID()
            let serial = "Libre2"
            let libre = Libre2(address: address.uuidString, name: serial, alias: nil, nsManagedObjectContext: core.mainManagedObjectContext)
            let peripheral = libre.blePeripheral
            peripheral.sensorSerialNumber = serial
            peripheral.webOOPEnabled = true
            peripheral.shouldconnect = true
            XCTAssertTrue(core.saveChangesSynchronously())
            XCTAssertTrue(apply(manager, at: start, offset: 24))
            let adjustmentID = try XCTUnwrap(manager.latestActiveBgAdjustment()?.id)

            let binding = DirectWatchPolicyControls.Binding(watchID: "Watch", deviceID: serial, sensorSessionID: sensor.id)
            let standby = DirectWatchPolicyControls.Standby.ID(binding: binding, generation: UUID(), revision: 1)
            let id = DirectWatchPolicyControls.Grant.ID(standby: standby, generation: UUID(), sequence: 1)
            let source = DirectWatchSingleLinkSource(peripheralID: libre.objectID.uriRepresentation(), address: address,
                                                     service: "FDE3", profileData: Data())
            peripheral.shouldconnect = false
            for phase in [DirectWatchPolicyControls.Grant.PhonePhase.releasingPhone(resumeData: nil),
                          .offeringGrant(resumeData: Data()), .collectingOnWatch, .releasingWatch,
                          .adoptingOnPhone(resumeData: Data())] {
                handoff = .init(grant: .phone(id, phase), source: source)
                manager.refreshSourceContext()
                XCTAssertTrue(manager.isBGAdjustmentEditingLocked)
                XCTAssertFalse(apply(manager, at: start, offset: -40, smoothing: true))
                XCTAssertTrue(manager.shouldAllowBgAdjustmentForCurrentSource())
                XCTAssertTrue(UserDefaults.standard.enableAdjustment)
                XCTAssertTrue(UserDefaults.standard.enableGlucoseAdjustment)
                XCTAssertEqual(manager.latestActiveBgAdjustment()?.id, adjustmentID)
            }

            peripheral.shouldconnect = true
            handoff = .init(grant: .phone(id, .returned(confirmed: false)), source: source)
            XCTAssertTrue(manager.isBGAdjustmentEditingLocked)
            handoff = .init(grant: .phone(id, .returned(confirmed: true)), source: source)
            manager.refreshSourceContext()
            XCTAssertFalse(manager.isBGAdjustmentEditingLocked)
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, 24)

            peripheral.shouldconnect = false
            manager.refreshSourceContext()
            XCTAssertFalse(manager.shouldAllowBgAdjustmentForCurrentSource())
            XCTAssertFalse(UserDefaults.standard.enableAdjustment)
            XCTAssertNil(manager.latestActiveBgAdjustment())
        }
    }

    @MainActor
    func testAutomaticProcessingPreservesWatchAdjustmentUntilAnExplicitEdit() throws {
        try withManager { manager, core, start in
            let sensor = SensorsAccessor(coreDataManager: core).fetchActiveSensor()
            XCTAssertTrue(apply(manager, at: start, offset: 10, smoothing: true))
            let adjusted = BgReading(timeStamp: start, sensor: sensor, calibration: nil, rawData: 75, deviceName: nil, nsManagedObjectContext: core.mainManagedObjectContext)
            let native = BgReading(timeStamp: start.addingTimeInterval(30), sensor: sensor, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: core.mainManagedObjectContext)
            adjusted.calculatedValue = 75
            adjusted.recordWatchAdjustment(.init(adjustedValue: 65, offsetInMgDl: -10))
            native.calculatedValue = 100
            native.recordWatchAdjustment(.init(adjustedValue: nil, offsetInMgDl: nil))
            XCTAssertTrue(core.saveChangesSynchronously())

            manager.processLatestReadings(previousVisibleReadingTimeStamp: nil)
            XCTAssertEqual(adjusted.calculatedValue, 75)
            XCTAssertEqual(adjusted.adjustedValue, 65)
            XCTAssertNil(native.adjustedValue)
            XCTAssertTrue(apply(manager, at: start, offset: 15))
            XCTAssertEqual(adjusted.calculatedValue, 75)
            XCTAssertEqual(adjusted.adjustedValue, 90)
            XCTAssertEqual(adjusted.watchAdjustedValue, 65)
            XCTAssertEqual(adjusted.usesWatchCollectedAdjustment?.boolValue, false)
            XCTAssertEqual(native.adjustedValue, 115)
        }
    }

    @MainActor
    func testLegacyOversizedOffsetIsNotSilentlyReplaced() throws {
        try withManager { manager, core, start in
            let defaults = UserDefaults.standard
            let identifier = try XCTUnwrap(defaults.postProcessingSourceContextIdentifier)
            // Exercise an exact match at a subsecond cutoff that rounds up through Unix time.
            let cutoff = Date(timeIntervalSinceReferenceDate: start.timeIntervalSinceReferenceDate.rounded(.up).nextUp.nextUp.nextUp)
            let legacy = BgAdjustmentsAccessor(coreDataManager: core).createBgAdjustment(timeStamp: cutoff, applyFromTimeStamp: cutoff, slope: 1, intercept: 80, adjustmentShapeType: 1, isEnabled: true, isBasicAdjustment: false, enteredBgValue: nil, sourceCalculatedValue: nil, sourceDescription: nil, sourceContextIdentifier: identifier, on: core.mainManagedObjectContext)
            defaults.enableAdjustment = true
            XCTAssertTrue(core.saveChangesSynchronously())
            XCTAssertFalse(apply(manager, at: cutoff, offset: 80))
            XCTAssertTrue(legacy.isEnabled)
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, 80)
            XCTAssertTrue(apply(manager, at: cutoff, offset: 50))
            XCTAssertFalse(legacy.isEnabled)
            XCTAssertEqual(manager.latestActiveBgAdjustment()?.intercept, 50)
        }
    }

    @MainActor
    func testPreviousSmoothingUsesTheLatestResultAsItsEndpoint() throws {
        try withManager { manager, core, start in
            let sensor = SensorsAccessor(coreDataManager: core).fetchActiveSensor()
            func reading(_ value: Double, at minute: Double) -> BgReading {
                let reading = BgReading(timeStamp: start.addingTimeInterval(.minutes(minute)), sensor: sensor,
                                        calibration: nil, rawData: value, deviceName: nil,
                                        nsManagedObjectContext: core.mainManagedObjectContext)
                reading.calculatedValue = value
                return reading
            }

            _ = reading(104, at: 0)
            _ = reading(104, at: 5.5)
            _ = reading(104, at: 11)
            _ = reading(104, at: 16.5)
            let spike = reading(130, at: 22)
            spike.smoothedValue = 118
            XCTAssertTrue(core.saveChangesSynchronously())

            XCTAssertTrue(apply(manager, at: start, offset: 0, glucose: false, smoothing: true))
            XCTAssertNil(spike.smoothedValue)
            XCTAssertEqual(spike.finalValue, 130)

            XCTAssertTrue(manager.updateLatestReadingSmoothing(mode: .medium))
            XCTAssertNil(spike.smoothedValue)
            XCTAssertEqual(spike.finalValue, 120)
            let earlier = BgReadingsAccessor(coreDataManager: core).getLatestBgReadings(
                limit: nil, fromDate: nil, forSensor: sensor, ignoreRawData: true, ignoreCalculatedValue: false
            ).filter { $0.id != spike.id }
            let historicalValues = earlier.map(\.historicalValue)
            XCTAssertTrue(manager.updateLatestReadingSmoothing(mode: .light))
            XCTAssertEqual(spike.finalValue, 122)
            XCTAssertTrue(manager.updateLatestReadingSmoothing(mode: .strong))
            XCTAssertEqual(spike.finalValue, 118)
            XCTAssertNotEqual(earlier.map(\.historicalValue), historicalValues)
            XCTAssertTrue(earlier.allSatisfy { $0.calculatedValue == 104 })
            XCTAssertEqual(UserDefaults.standard.postProcessingApplyFromTimeStamp, start)

            let next = reading(132, at: 27.5)
            XCTAssertTrue(core.saveChangesSynchronously())
            _ = manager.processLatestReadings(previousVisibleReadingTimeStamp: spike.timeStamp)
            XCTAssertNil(spike.latestSmoothedValue)
            XCTAssertNotNil(spike.smoothedValue)
            XCTAssertEqual(spike.calculatedValue, 130)
            XCTAssertEqual(next.finalValue, 132)
            XCTAssertEqual(next.calculatedValueSlope * 330_000, next.finalValue - spike.finalValue, accuracy: 0.001)
            XCTAssertNil(next.smoothedValue)
        }
    }

    @MainActor
    func testAnchoredHistoricalSmoothingPreservesAReboundAndAnIsolatedSpike() throws {
        try withManager { manager, _, start in
            let rebound = [105.0, 94, 84, 74, 67, 63, 61, 64, 75]
            let dates = rebound.indices.map { start.addingTimeInterval(.minutes(Double($0 * 5))) }
            let legacy = manager.smoothedValuesSeparatedByReadingGap(values: rebound, readingDates: dates, smoothingStrength: 1)
            XCTAssertLessThan(legacy[7], 64)

            for algorithm in BgSmoothingAlgorithm.allCases {
                let fit = manager.smoothedValuesSeparatedByReadingGap(
                    values: rebound, readingDates: dates, smoothingStrength: 1, smoothingAlgorithm: algorithm, preserveLatestValue: true
                )
                XCTAssertEqual(fit.last, 75)
                XCTAssertGreaterThanOrEqual(fit[7], 64)
                XCTAssertLessThanOrEqual(fit[7], 75)
            }

            let flat = Array(repeating: 130.0, count: dates.count - 1)
            let previous = zip(dates, flat).map { LatestReadingSmoothing.Sample(date: $0, value: $1) }
            let spike = LatestReadingSmoothing.Sample(date: dates[8], value: 141)
            let live = LatestReadingSmoothing.value(for: spike, previous: previous, mode: .strong)
            XCTAssertEqual(live, 132.45, accuracy: 0.001)
            let fit = manager.smoothedValuesSeparatedByReadingGap(
                values: flat + [live], readingDates: dates, smoothingStrength: 1, preserveLatestValue: true
            )
            XCTAssertEqual(fit.last, live)
            XCTAssertEqual(fit[7], 130, accuracy: 2)
        }
    }

    @MainActor
    func testApplyingFromNowKeepsTheLiveTrendFromEarlierReadings() throws {
        try withManager { manager, core, start in
            let sensor = SensorsAccessor(coreDataManager: core).fetchActiveSensor()
            let readings = [104.0, 104, 104, 130].enumerated().map { index, value in
                let reading = BgReading(timeStamp: start.addingTimeInterval(.minutes(Double(index * 5))), sensor: sensor,
                                        calibration: nil, rawData: value, deviceName: nil,
                                        nsManagedObjectContext: core.mainManagedObjectContext)
                reading.calculatedValue = value
                return reading
            }
            XCTAssertTrue(core.saveChangesSynchronously())
            let latest = try XCTUnwrap(readings.last)
            XCTAssertTrue(apply(manager, at: latest.timeStamp, offset: 0, glucose: false, smoothing: true, liveMode: .medium))
            XCTAssertEqual(latest.finalValue, 120)
            XCTAssertFalse(latest.hideSlope)
            XCTAssertEqual(latest.calculatedValueSlope * 300_000, 16, accuracy: 0.001)
        }
    }

    @MainActor
    func testTurningOffLatestSmoothingRefreshesStoredSlope() throws {
        try withManager { manager, core, start in
            let sensor = SensorsAccessor(coreDataManager: core).fetchActiveSensor()
            let readings = [104.0, 104, 104, 130].enumerated().map { index, value in
                let reading = BgReading(timeStamp: start.addingTimeInterval(.minutes(Double(index * 5))), sensor: sensor,
                                        calibration: nil, rawData: value, deviceName: nil,
                                        nsManagedObjectContext: core.mainManagedObjectContext)
                reading.calculatedValue = value
                return reading
            }
            XCTAssertTrue(core.saveChangesSynchronously())
            let latest = try XCTUnwrap(readings.last)
            XCTAssertTrue(manager.updateLatestReadingSmoothing(mode: .medium))
            XCTAssertEqual(latest.finalValue, 120)
            XCTAssertEqual(latest.calculatedValueSlope * 300_000, 16, accuracy: 0.001)

            XCTAssertTrue(manager.updateLatestReadingSmoothing(mode: .off))
            XCTAssertEqual(latest.finalValue, 130)
            XCTAssertEqual(latest.calculatedValueSlope * 300_000, 26, accuracy: 0.001)
        }
    }

    @MainActor
    func testOneMinuteFollowerReadingsKeepTheirTrendWhenProcessedFromThePreviousReading() throws {
        try withManager { manager, core, start in
            UserDefaults.standard.isMaster = false
            manager.refreshSourceContext()
            UserDefaults.standard.postProcessingStartTimeStamp = start.addingTimeInterval(-1)
            UserDefaults.standard.postProcessingApplyFromTimeStamp = start.addingTimeInterval(-1)

            func reading(atMinute minute: Int) -> BgReading {
                let value = 100.0 + 2.0 * Double(minute)
                let reading = BgReading(timeStamp: start.addingTimeInterval(.minutes(Double(minute))), sensor: nil,
                                        calibration: nil, rawData: value, deviceName: nil,
                                        nsManagedObjectContext: core.mainManagedObjectContext)
                reading.calculatedValue = value
                return reading
            }

            let earlier = (0...9).map(reading(atMinute:))
            XCTAssertTrue(core.saveChangesSynchronously())
            _ = manager.processBgReadings(processingStartDateOverride: start)
            let previous = try XCTUnwrap(earlier.last)
            XCTAssertFalse(previous.hideSlope)

            // A follower without background keep-alive processes each download from just before its previous latest reading.
            let latest = reading(atMinute: 10)
            XCTAssertTrue(core.saveChangesSynchronously())
            _ = manager.processBgReadings(
                processingStartDateOverride: previous.timeStamp.addingTimeInterval(-1),
                downstreamGate: .newerVisibleReading(previousTimeStamp: previous.timeStamp)
            )

            XCTAssertFalse(latest.hideSlope)
            XCTAssertEqual(latest.calculatedValueSlope * 60_000, 2, accuracy: 0.001)
            XCTAssertFalse(previous.hideSlope)
            XCTAssertEqual(previous.calculatedValueSlope * 60_000, 2, accuracy: 0.001)
        }
    }

    @MainActor
    func testAdjustmentAppliedFromAReadingTakesNoTrendFromEarlierReadings() throws {
        try withManager { manager, core, start in
            let sensor = SensorsAccessor(coreDataManager: core).fetchActiveSensor()
            let readings = [100.0, 102, 104, 106, 108].enumerated().map { index, value in
                let reading = BgReading(timeStamp: start.addingTimeInterval(.minutes(Double(index * 5))), sensor: sensor,
                                        calibration: nil, rawData: value, deviceName: nil,
                                        nsManagedObjectContext: core.mainManagedObjectContext)
                reading.calculatedValue = value
                return reading
            }
            XCTAssertTrue(core.saveChangesSynchronously())

            XCTAssertTrue(apply(manager, at: readings[3].timeStamp, offset: 18))

            // The reading before it is not adjusted, so a trend across the two would show the offset as a rise.
            XCTAssertEqual(readings[3].finalValue, 124)
            XCTAssertTrue(readings[3].hideSlope)
            XCTAssertFalse(readings[4].hideSlope)
            XCTAssertEqual(readings[4].calculatedValueSlope * 60_000, 0.4, accuracy: 0.001)
        }
    }

    @MainActor
    func testTurningOffOneAdjustmentRetainsItsAppliedValueForThisSource() throws {
        try withManager { manager, _, start in
            XCTAssertTrue(apply(manager, at: start, offset: 18, slope: 1.10, curve: true))
            XCTAssertTrue(apply(manager, at: start, offset: 0, slope: 1.20, glucose: false, curve: true))
            XCTAssertEqual(manager.adjustmentEditingPreferences.offset, 18)
            XCTAssertEqual(manager.adjustmentEditingPreferences.scale, 1.20)

            XCTAssertTrue(apply(manager, at: start, offset: 0, glucose: false))
            XCTAssertEqual(manager.adjustmentEditingPreferences.offset, 18)
            XCTAssertEqual(manager.adjustmentEditingPreferences.scale, 1.20)

            manager.handleSourceContextChanged()
            XCTAssertEqual(manager.adjustmentEditingPreferences.offset, 0)
            XCTAssertEqual(manager.adjustmentEditingPreferences.scale, 1)
        }
    }

    @MainActor
    private func apply(_ manager: BgPostProcessingManager, at start: Date, offset: Double, slope: Double = 1, glucose: Bool = true, curve: Bool = false, smoothing: Bool = false, liveMode: LatestReadingSmoothing.Mode? = nil) -> Bool {
        manager.applyPostProcessing(enableGlucoseAdjustment: glucose, enableCurveAdjustment: curve, slope: slope, intercept: offset, adjustmentShapeType: .neutral, applyFromTimeStamp: start, isBasicAdjustment: false, enteredBgValue: nil, sourceCalculatedValue: nil, enableSmoothing: smoothing, useFiveMinuteReadings: false, smoothingPeriodInMinutes: ConstantsBgSmoothing.defaultSmoothingPeriodInMinutes, smoothingStrength: 1, latestReadingSmoothingMode: liveMode)
    }

    @MainActor
    private func withManager(readSavedWatchCollectionHandover: @escaping () throws -> DirectWatchSettings.SingleLinkHandoff? = { nil },
                             _ body: (BgPostProcessingManager, CoreDataManager, Date) throws -> Void) throws {
        let defaults = UserDefaults.standard
        let keys: [UserDefaults.Key] = [.isMaster, .transmitterTypeAsString, .enableAdjustment,
            .enableGlucoseAdjustment, .enableCurveAdjustment, .enableSmoothing, .bgSmoothingStrength,
            .enableLatestReadingSmoothing, .latestReadingSmoothingStrength, .bgAdjustmentEditingPreferences,
            .loopShareSmoothedLatestReading, .loopShareLiveReadings,
            .bgSmoothingAlgorithm, .bgSmoothingPeriodInMinutes, .useFiveMinuteReadings,
            .postProcessingSourceContextIdentifier, .activeSensorStartDate, .postProcessingApplyFromTimeStamp,
            .postProcessingStartTimeStamp, .fiveMinuteReadingsStartTimeStamp]
        let original = keys.map { ($0.rawValue, defaults.object(forKey: $0.rawValue)) }
        let oldLiveState = LatestReadingSmoothing.liveState
        defer {
            for (key, value) in original { defaults.set(value, forKey: key) }
            LatestReadingSmoothing.liveState = oldLiveState
        }
        LatestReadingSmoothing.liveState = nil
        keys.forEach { defaults.removeObject(forKey: $0.rawValue) }
        defaults.isMaster = true
        defaults.cgmTransmitterTypeAsString = CGMTransmitterType.dexcomG7.rawValue
        let core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let start = Date().addingTimeInterval(-60)
        _ = Sensor(startDate: start, nsManagedObjectContext: core.mainManagedObjectContext)
        XCTAssertTrue(core.saveChangesSynchronously())
        let manager = BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nil, healthKitManager: nil,
                                              readSavedWatchCollectionHandover: readSavedWatchCollectionHandover)
        manager.refreshSourceContext()
        try body(manager, core, start)
    }
}
