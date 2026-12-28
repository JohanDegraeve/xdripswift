import CoreData
import HealthKit
import XCTest
@testable import xdrip

/// Both devices upload to one server, with their real upload code. The iPhone imports the readings with its real import.
@MainActor
final class DirectWatchAutoHandoffUploadTests: XCTestCase {
    private static let keys: [UserDefaults.Key] = [
        .nightscoutEnabled, .nightscoutUrl, .nightscoutPort, .nightscoutAPIKey, .nightscoutToken, .isMaster, .masterUploadDataToNightscout,
        .timeStampLatestNSUploadedBgReadingToNightscout, .nightscoutUseSchedule, .nightscoutSchedule, .storeFrequentReadingsInNightscout,
        .uploadReadingstoDexcomShare, .dexcomShareAccountName, .dexcomSharePassword, .dexcomShareUploadSerialNumber, .useUSDexcomShareurl,
        .dexcomShareUploadUseSchedule, .dexcomShareUploadSchedule, .timeStampLatestDexcomShareUploadedBgReading, .transmitterTypeAsString, .useFiveMinuteReadings,
        .fiveMinuteReadingsStartTimeStamp, .postProcessingStartTimeStamp, .postProcessingSourceContextIdentifier, .activeSensorStartDate,
        .enableAdjustment, .enableGlucoseAdjustment, .enableCurveAdjustment, .enableSmoothing, .enableLatestReadingSmoothing,
        .postProcessingApplyFromTimeStamp, .bgAdjustmentEditingPreferences, .bgSmoothingStrength, .bgSmoothingAlgorithm, .bgSmoothingPeriodInMinutes
    ]
    private static let otherKeys = [
        NightscoutSyncManager.historicalBgQueueKey, "dexcomShareDirectWatchBackfillReceipts", "pendingHealthKitReplacements",
        HealthKitManager.missedWatchReadingsKey,
        DirectWatchUploadSettings.enabledKey, DirectWatchUploadSettings.enabledSinceKey, DirectWatchUploadSettings.nightscoutEnabledSinceKey,
        DirectWatchUploadSettings.dexcomShareEnabledSinceKey, DirectWatchSettings.revisionKey
    ] + stateKeys
    private static let stateKeys = [DirectWatchUploadService.nightscout, .dexcomShare].map(BgReadingsAccessor.stateKey)

    private let defaults = UserDefaults.standard
    private var saved: [(String, Any?)] = []
    private var directory: URL!
    private var watchDirectory: URL!
    private var core: CoreDataManager!
    private var sensor: Sensor!
    private var accessor: BgReadingsAccessor!
    private var nightscout: NightscoutSyncManager!
    private var share: DexcomShareUploadManager!
    private var phone: RootApplicationCoordinator!
    private var now = Date()

    // The parts of the Watch's collector that matter here.
    private var watch: DirectWatchUploadCoordinator!
    private var spacing: DirectWatchUploadSpacing?
    private var readings: [DirectWatchBgReading] = []
    private var pending: Set<String> = []

    override func setUp() async throws {
        now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 5).rounded())
        saved = (Self.keys.map(\.rawValue) + Self.otherKeys).map { ($0, defaults.object(forKey: $0)) }
        saved.forEach { defaults.removeObject(forKey: $0.0) }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        watchDirectory = directory
        URLProtocol.registerClass(StubServer.self)
        StubServer.reset()

        defaults.isMaster = true
        defaults.cgmTransmitterTypeAsString = CGMTransmitterType.Libre2.rawValue
        defaults.masterUploadDataToNightscout = true
        defaults.nightscoutUrl = "https://first.invalid"
        defaults.nightscoutAPIKey = "test"
        defaults.nightscoutEnabled = true
        defaults.uploadReadingstoDexcomShare = true
        defaults.dexcomShareAccountName = "test-\(UUID().uuidString)"
        defaults.dexcomSharePassword = "test"
        defaults.dexcomShareUploadSerialNumber = "AB12345678"
        defaults.set(true, forKey: DirectWatchUploadSettings.enabledKey)
        for key in Self.otherKeys where key.hasSuffix("EnabledSince") { defaults.set(Date.distantPast, forKey: key) }
        defaults.set(5.0, forKey: DirectWatchSettings.revisionKey)
        // The iPhone's last own reading is a bit older than those of the Watch.
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(8 * 24 * 60)

        core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        sensor = Sensor(startDate: minutesAgo(9 * 24 * 60), nsManagedObjectContext: core.mainManagedObjectContext)
        XCTAssertTrue(core.saveChangesSynchronously())
        accessor = BgReadingsAccessor(coreDataManager: core)
        startPhone()
        startWatch()
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(StubServer.self)
        // Only the Watch app uses these, so the iPhone has nothing else there.
        for service in ["nightscout", "dexcomShare"] {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.\(service)"] as CFDictionary)
        }
        (phone, nightscout, share, watch) = (nil, nil, nil, nil)
        saved.forEach { defaults.set($0.1, forKey: $0.0) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func minutesAgo(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    // MARK: - Devices

    private func startPhone() {
        nightscout = NightscoutSyncManager(coreDataManager: core, messageHandler: nil)
        share = DexcomShareUploadManager(bgReadingsAccessor: accessor, messageHandler: nil)
        phone = RootApplicationCoordinator(importingWith: core, activeSensor: sensor, nightscout: nightscout, dexcomShare: share,
                                           postProcessing: BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil,
                                                                                   readSavedWatchCollectionHandover: { nil }))
    }

    /// A Watch and an iPhone without any readings.
    private func startOver() throws {
        StubServer.reset()
        rows().forEach(core.mainManagedObjectContext.delete)
        XCTAssertTrue(core.saveChangesSynchronously())
        (readings, pending) = ([], [])
        Self.stateKeys.forEach(defaults.removeObject)
        defaults.removeObject(forKey: "dexcomShareDirectWatchBackfillReceipts")
        watchDirectory = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        startWatch()
    }

    private func startWatch() {
        watch = DirectWatchUploadCoordinator(nightscoutUploader: .init(directory: watchDirectory, send: StubServer.fromWatch),
                                             dexcomShareUploader: .init(directory: watchDirectory, send: StubServer.fromWatch))
        sendSettings()
        watch.reconcileStagedReadings(in: readings)
        watch.giveBack(in: readings, except: pending)
        watch.retryPendingUploads()
    }

    /// The iPhone's current settings reach the Watch.
    private func sendSettings() {
        DirectWatchSettings.advanceRevision()
        let settings = DirectWatchSingleLinkPhoneCoordinator.makeAutomaticSettings(
            alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), watchCollectionAdjustment: nil)
        XCTAssertTrue(settings.isValid)
        spacing = settings.uploadSpacing
        watch.receiveSingleLinkUploadConfiguration(settings, grantSaved: true)
    }

    private func collect(_ minutes: Double, isHistory: Bool = false, isReachable: Bool = false, at time: Date = .now, adjustment: WatchCollectionAdjustment? = nil) {
        var reading = DirectWatchBgReading(id: "test-\(minutes)", physicalSensorSessionId: "session", timeStamp: minutesAgo(minutes), mgDl: 100,
                                           overlapWindow: 30, watchCollectedAt: minutesAgo(minutes), watchBackfilled: isHistory, isAutomatic: true)
        reading.watchAdjustment = adjustment?.result(for: reading)
        let leftOut = watch.stageAutomaticReading(reading, alongside: readings, phoneReachable: isReachable, services: [.nightscout, .dexcomShare], spacing: spacing, now: time)
        (reading.watchNightscoutOwned, reading.watchDexcomShareOwned) = (leftOut.nightscout, leftOut.dexcomShare)
        readings.append(reading)
        readings.sort { $0.timeStamp > $1.timeStamp }
        pending.insert(reading.id)
        watch.reconcileStagedReadings(in: [reading])
        watch.retryPendingUploads()
    }

    private func nextBatch() -> Data? {
        let batch = DirectWatchSingleLinkPolicy.pendingSyncBatch(readings, pendingIDs: pending, deferredIDs: [], preferredSensorID: nil, now: Date())
        return batch.isEmpty ? nil : DirectWatchBgReading.encodeSyncBatch(
            newestFirst: batch.map { watch.forPhone($0) }, maximumBytes: ConstantsDirectWatch.maximumSyncBatchBytes)?.data
    }

    private func importOnPhone(_ data: Data) throws -> [String] {
        importOnPhone(try JSONDecoder().decode([DirectWatchBgReading].self, from: data))
    }

    private func importOnPhone(_ readings: [DirectWatchBgReading]) -> [String] {
        let batch = DirectWatchImportBatch(readings: readings,
                                           source: .init(transmitterType: .Libre2, deviceName: "test"), historyOnly: false)
        return phone.persistWatchReadings(batch, sensor: sensor, coreDataManager: core, bgReadingsAccessor: accessor)
    }

    private func confirm(_ ids: [String]) {
        pending.subtract(ids)
        watch.giveBack(Set(ids))
    }

    private func syncAll() async throws {
        while let batch = nextBatch() {
            let ids = try importOnPhone(batch)
            XCTAssertFalse(ids.isEmpty)
            guard !ids.isEmpty else { return }
            confirm(ids)
        }
        try await settle()
    }

    /// The iPhone's next own reading starts its normal uploads.
    private func phoneUploads() async throws {
        nightscout.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
        share.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
        try await settle()
    }

    /// Until no request is open and nothing was requested for a while. A slow machine only makes this take longer.
    private func settle() async throws {
        var (last, quiet) = (-1, 0)
        for _ in 0..<600 where quiet < 6 {
            try await Task.sleep(for: .milliseconds(50))
            let isWaiting = await URLSession.shared.allTasks.contains { $0.originalRequest.map(StubServer.canInit) == true }
            quiet = StubServer.requests == last && !isWaiting && !watch.isUploading ? quiet + 1 : 0
            last = StubServer.requests
        }
        XCTAssertEqual(quiet, 6, "the uploads didn't end")
    }

    private func watchUploads() async throws {
        watch.retryPendingUploads()
        try await settle()
    }

    private func minutes(_ dates: some Sequence<Date>) -> [Double] { dates.map { now.timeIntervalSince($0) / 60 }.sorted() }

    private func assertServer(_ expected: [Double], shareExpected: [Double]? = nil, line: UInt = #line) {
        XCTAssertEqual(minutes(StubServer.nightscout.keys), expected.sorted(), "Nightscout", line: line)
        XCTAssertEqual(minutes(StubServer.share), (shareExpected ?? expected).sorted(), "Dexcom Share", line: line)
    }

    // MARK: - Tests

    func testWhatTheWatchSentIsNotSentAgain() async throws {
        for minute in stride(from: 30.0, through: 5, by: -5) { collect(minute) }
        try await watchUploads()
        assertServer([5, 10, 15, 20, 25, 30])
        try await syncAll()
        try await phoneUploads()
        assertServer([5, 10, 15, 20, 25, 30])
        XCTAssertEqual(StubServer.nightscoutPosts.count, 6)
        XCTAssertEqual(StubServer.sharePosts.count, 6)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount + watch.dexcomShareUploader.pendingCount, 0)
    }

    func testTheIPhoneSendsWhatTheWatchCouldNotSend() async throws {
        StubServer.mode = .down
        for minute in stride(from: 40.0, through: 1, by: -1) { collect(minute) }
        try await watchUploads()
        assertServer([])
        // The iPhone has already uploaded a newer reading of its own.
        defaults.timeStampLatestNightscoutUploadedBgReading = now
        defaults.timeStampLatestDexcomShareUploadedBgReading = now
        StubServer.mode = .up
        try await syncAll()
        assertServer([5, 10, 15, 20, 25, 30, 35, 40])
        XCTAssertTrue(StubServer.nightscoutPosts.flatMap { $0 }.allSatisfy { !$0.hasID }, "another _id would be refused for an entry of the Watch")
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 8)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount + watch.dexcomShareUploader.pendingCount, 0)
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 8)
    }

    func testALostAnswerLosesNoReading() async throws {
        StubServer.mode = .answerLost
        collect(20)
        try await watchUploads()
        assertServer([20])
        StubServer.mode = .down
        collect(15)
        collect(10)
        try await watchUploads()
        StubServer.mode = .up
        try await syncAll()
        // One of the three is a duplicate for Dexcom Share, which refuses the whole request.
        assertServer([10, 15, 20])
    }

    func testAConfirmationThatCrossesTheUpload() async throws {
        StubServer.holdsWatch = true
        collect(10)
        for _ in 0..<40 where StubServer.held < 2 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(StubServer.held, 2)
        let ids = try importOnPhone(try XCTUnwrap(nextBatch()))
        confirm(ids)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 0)
        StubServer.holdsWatch = false
        try await settle()
        try await phoneUploads()
        assertServer([10])
        XCTAssertFalse(watch.nightscoutUploader.isUploading)
    }

    func testAnUploadIsNotLostByACrashOfTheIPhone() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        let data = try XCTUnwrap(nextBatch())
        // It stored one row and ended before it queued the upload. The Watch got no answer.
        let row = BgReading(timeStamp: minutesAgo(30), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                            nsManagedObjectContext: core.mainManagedObjectContext)
        row.calculatedValue = 100
        row.id = BgReading.automaticWatchIDPrefix + row.id
        row.valueIsFromWatch = true
        row.watchReceivedAt = Date()
        row.phoneCollectedLive = false
        XCTAssertTrue(core.saveChangesSynchronously())
        startPhone()
        XCTAssertEqual(try importOnPhone(data).count, 2)
        try await settle()
        // It ended again, after everything was queued and before the Watch heard of it.
        startPhone()
        StubServer.mode = .up
        XCTAssertEqual(try importOnPhone(data).count, 2)
        try await phoneUploads()
        assertServer([20, 30])
        confirm(readings.map(\.id))
        try await watchUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 2)
    }

    /// The app of the Watch ended after the iPhone's answer was saved, and before the uploads were given back.
    func testACrashOfTheWatchAfterTheAnswerSendsNothingTwice() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        let ids = try importOnPhone(try XCTUnwrap(nextBatch()))
        XCTAssertEqual(ids.count, 2)
        try await settle()
        pending.subtract(ids)
        collect(10)
        StubServer.mode = .up
        startWatch()
        XCTAssertEqual([watch.nightscoutUploader.pendingCount, watch.dexcomShareUploader.pendingCount], [1, 1])
        try await settle()
        assertServer([10])
        try await phoneUploads()
        assertServer([10, 20, 30])
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 3)
        XCTAssertEqual(StubServer.sharePosts.flatMap { $0 }.count, 3)
    }

    /// The Watch packed the reading before its own upload ended, and the iPhone gets that message first. Both send the same time.
    func testAMessageFromBeforeTheUploadIsSentAgain() async throws {
        collect(20)
        let packedEarly = try XCTUnwrap(nextBatch())
        try await watchUploads()
        assertServer([20])
        _ = try importOnPhone(packedEarly)
        try await phoneUploads()
        assertServer([20])
        XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [1, 1])
        XCTAssertEqual(StubServer.sharePosts.map(\.count), [1, 1])
    }

    /// The news that the Watch sent it counts until the iPhone sends.
    func testALateSentStillCounts() async throws {
        collect(20)
        let packedEarly = try XCTUnwrap(nextBatch())
        try await watchUploads()
        defaults.nightscoutUseSchedule = true
        defaults.nightscoutSchedule = "0"
        defaults.uploadReadingstoDexcomShare = false
        _ = try importOnPhone(packedEarly)
        try await phoneUploads()
        _ = try importOnPhone(try XCTUnwrap(nextBatch()))
        defaults.nightscoutUseSchedule = false
        defaults.uploadReadingstoDexcomShare = true
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [1])
        XCTAssertEqual(StubServer.sharePosts.map(\.count), [1])
    }

    /// The iPhone chooses when it sends, not when the readings arrive.
    func testASettingThatChangesWhileReadingsWait() async throws {
        for isFrequent in [false, true] {
            try startOver()
            defaults.storeFrequentReadingsInNightscout = !isFrequent
            StubServer.mode = .down
            for minute in stride(from: 10.0, through: 1, by: -1) { collect(minute) }
            try await syncAll()
            defaults.storeFrequentReadingsInNightscout = isFrequent
            StubServer.mode = .up
            try await phoneUploads()
            assertServer(isFrequent ? (1...10).map(Double.init) : [5, 10], shareExpected: [5, 10])
        }
    }

    func testARequestThatSucceededIsNotRepeatedAfterALaterOneFailed() async throws {
        defaults.uploadReadingstoDexcomShare = false
        for index in 1...301 { automaticRow(Double(index * 5)) }
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.failsAfterPosts = 1
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscout.count, 300)
        StubServer.failsAfterPosts = nil
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscout.count, 301)
        XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [300, 1])
        // Without a failure, one upload sends everything.
        StubServer.reset()
        rows().forEach { $0.watchNightscoutOwned = false }
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [300, 1])
    }

    /// Dexcom Share gets the last eight hours. The reading just before them still counts as a neighbour.
    func testTheStartOfThePeriodKeepsTheSpacing() async throws {
        XCTAssertTrue(share.checkAutomaticDestination(), "from here on, it is known which account got a reading")
        automaticRow(481).watchDexcomShareOwned = true
        for minute in [479.0, 478, 477, 470] { automaticRow(minute) }
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [470])
        // Another account got neither of them.
        StubServer.reset()
        defaults.dexcomShareAccountName = "other-\(UUID().uuidString)"
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [470, 479])
        // Only a neighbour, not one to send.
        try startOver()
        automaticRow(482)
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        XCTAssertEqual(StubServer.share, [])
    }

    /// The choice is made on the main thread before each upload.
    func testAWeekOfReadingsEachMinuteIsChosenQuickly() {
        remember("test")
        for minute in 1...(7 * 24 * 60 - 10) { automaticRow(Double(minute)).watchNightscoutOwned = minute % 5 == 0 }
        XCTAssertTrue(core.saveChangesSynchronously())
        let startedAt = Date()
        let chosen = accessor.automaticReadingsToUpload(to: .nightscout, destination: "test", since: minutesAgo(7 * 24 * 60), lastUpload: nil, minutesApart: 4.75)
        let seconds = Date().timeIntervalSince(startedAt)
        print("CHOICE took \(seconds) s")
        XCTAssertLessThanOrEqual(chosen.count, 1)
        XCTAssertLessThan(seconds, 2)
    }

    func testTurningDexcomShareOffAndOnKeepsWhatWasSent() async throws {
        collect(20)
        try await watchUploads()
        assertServer([20])
        for isOn in [false, true] {
            defaults.uploadReadingstoDexcomShare = isOn
            sendSettings()
        }
        XCTAssertEqual(watch.forPhone(readings[0]).watchDexcomShareOwned, true)
    }

    /// The Watch doesn't upload, but knows the new account before it delivers its readings.
    func testAChangedAccountWhileTheWatchMayNotUpload() async throws {
        for changesAccount in [true, false] {
            try startOver()
            defaults.set(true, forKey: DirectWatchUploadSettings.enabledKey)
            sendSettings()
            collect(20)
            try await watchUploads()
            assertServer([20])
            defaults.set(false, forKey: DirectWatchUploadSettings.enabledKey)
            if changesAccount { defaults.dexcomShareAccountName = "other-\(UUID().uuidString)" }
            try await settle()
            sendSettings()
            StubServer.reset()
            try await syncAll()
            try await phoneUploads()
            XCTAssertEqual(minutes(StubServer.share), changesAccount ? [20] : [])
        }
    }

    func testTheIPhoneUsesItsOwnCurrentSettings() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        StubServer.mode = .up
        // Turned off meanwhile.
        defaults.nightscoutEnabled = false
        defaults.uploadReadingstoDexcomShare = false
        try await syncAll()
        try await phoneUploads()
        assertServer([])
        // On again, but outside the schedule.
        defaults.nightscoutUseSchedule = true
        defaults.nightscoutSchedule = "0"
        defaults.nightscoutEnabled = true
        try await phoneUploads()
        assertServer([])
        defaults.nightscoutUseSchedule = false
        defaults.uploadReadingstoDexcomShare = true
        try await phoneUploads()
        assertServer([20, 30])
    }

    func testAChangedAddressGetsTheReadings() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        StubServer.mode = .up
        StubServer.forget()
        defaults.nightscoutUrl = "https://second.invalid"
        try await settle()
        try await syncAll()
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [20, 30])
        XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
    }

    /// The Watch hears of the new address before the iPhone has its readings.
    func testNothingGoesToTheOldAddressAfterAChange() async throws {
        collect(40)
        try await settle()
        assertServer([40])
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        defaults.nightscoutUrl = "https://second.invalid"
        let account = defaults.dexcomShareAccountName
        defaults.dexcomShareAccountName = "other-\(UUID().uuidString)"
        try await settle()
        StubServer.reset()
        sendSettings()
        try await watchUploads()
        assertServer([])
        XCTAssertEqual(StubServer.requests, 0)
        let batch = try JSONDecoder().decode([DirectWatchBgReading].self, from: XCTUnwrap(nextBatch()))
        XCTAssertTrue(batch.allSatisfy { $0.watchNightscoutOwned != true && $0.watchDexcomShareOwned != true }, "also not the one the old address got")
        try await syncAll()
        try await phoneUploads()
        assertServer([20, 30, 40])
        XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
        XCTAssertNotEqual(defaults.dexcomShareAccountName, account)
    }

    /// The Watch asks the old address whether it has the reading, and the change arrives during that request.
    func testAnAddressThatChangesDuringARequest() async throws {
        StubServer.mode = .down
        collect(30)
        try await watchUploads()
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 1)
        StubServer.mode = .up
        StubServer.holdsWatchReads = true
        // Settings that change something make it try again.
        defaults.nightscoutAPIKey = "changed"
        sendSettings()
        for _ in 0..<40 where StubServer.held < 1 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertGreaterThan(StubServer.held, 0)
        defaults.nightscoutUrl = "https://second.invalid"
        sendSettings()
        StubServer.holdsWatchReads = false
        try await watchUploads()
        XCTAssertTrue(StubServer.nightscoutPosts.isEmpty)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 0)
    }

    /// As before the first import. Without it, the flags of automatic rows don't count.
    private func remember(_ destination: String) {
        _ = accessor.checkedReadings(for: .nightscout, destination: destination, since: minutesAgo(60), lastUpload: nil, beforeImport: true)
    }

    private func rows() -> [BgReading] {
        accessor.getBgReadings(from: minutesAgo(8 * 24 * 60), to: now.addingTimeInterval(1), on: core.mainManagedObjectContext, includingSuppressed: true)
    }

    @discardableResult private func automaticRow(_ minutes: Double) -> BgReading {
        let row = ownRow(minutes, isLive: false)
        row.id = BgReading.automaticWatchIDPrefix + row.id
        row.valueIsFromWatch = true
        row.watchReceivedAt = Date()
        return row
    }

    @discardableResult private func ownRow(_ minutes: Double, isLive: Bool = true) -> BgReading {
        let row = BgReading(timeStamp: minutesAgo(minutes), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                            nsManagedObjectContext: core.mainManagedObjectContext)
        row.calculatedValue = 100
        row.phoneCollectedLive = NSNumber(value: isLive)
        return row
    }

    /// The Watch chose with the setting it had. The iPhone uses its own, whether or not the Watch has heard of it.
    func testAChangedUploadIntervalWhileApart() async throws {
        for (before, watchHears) in [(false, false), (false, true), (true, false), (true, true)] {
            try startOver()
            defaults.storeFrequentReadingsInNightscout = before
            sendSettings()
            for minute in stride(from: 40.0, through: 21, by: -1) { collect(minute) }
            try await watchUploads()
            let sentByWatch = minutes(StubServer.nightscout.keys)
            XCTAssertEqual(sentByWatch.count, before ? 20 : 4)
            StubServer.mode = .down
            for minute in stride(from: 20.0, through: 1, by: -1) { collect(minute) }
            defaults.storeFrequentReadingsInNightscout = !before
            if watchHears { sendSettings() }
            StubServer.mode = .up
            try await syncAll()
            try await phoneUploads()
            let all = Array(stride(from: 1.0, through: 40, by: 1))
            assertServer(before ? [1, 6, 11, 16].map { 17 - $0 } + sentByWatch : all, shareExpected: Array(stride(from: 5.0, through: 40, by: 5)))
        }
    }

    /// The confirmation was lost, so the Watch sends the same readings again, also ones that were left out.
    func testTheSameBatchAgainUploadsNothingMore() async throws {
        StubServer.mode = .down
        for minute in stride(from: 40.0, through: 1, by: -1) { collect(minute) }
        let data = try XCTUnwrap(nextBatch())
        StubServer.mode = .up
        XCTAssertFalse(try importOnPhone(data).isEmpty)
        try await phoneUploads()
        let sent = minutes(StubServer.nightscout.keys)
        XCTAssertFalse(sent.isEmpty)
        XCTAssertEqual(rows().filter(\.watchNightscoutOwned).count, sent.count)
        XCTAssertEqual(rows().filter(\.watchDexcomShareOwned).count, StubServer.share.count)
        let posts = (StubServer.nightscoutPosts.count, StubServer.sharePosts.count)
        startPhone()
        XCTAssertFalse(try importOnPhone(data).isEmpty)
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.count, posts.0)
        XCTAssertEqual(StubServer.sharePosts.count, posts.1)
    }

    /// Once queued and not sent, once sent. The new address has nothing in both cases.
    func testAChangedAddressAfterTheIPhoneTookOver() async throws {
        for wasSent in [false, true] {
            StubServer.reset()
            defaults.nightscoutUrl = "https://first.invalid"
            defaults.dexcomShareAccountName = "first-\(UUID().uuidString)"
            try await settle()
            try startOver()
            StubServer.mode = .down
            for minute in stride(from: 30.0, through: 1, by: -1) { collect(minute) }
            StubServer.mode = wasSent ? .up : .down
            try await syncAll()
            try await phoneUploads()
            assertServer(wasSent ? [5, 10, 15, 20, 25, 30] : [])
            StubServer.reset()
            defaults.nightscoutUrl = "https://second.invalid"
            defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
            try await settle()
            try await phoneUploads()
            assertServer([5, 10, 15, 20, 25, 30])
            XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
        }
    }

    /// Smoothing or an adjustment changes values that Nightscout has, from either device. It doesn't add the ones left out.
    func testLaterChangesReachNightscout() async throws {
        for minute in stride(from: 20.0, through: 11, by: -1) { collect(minute) }
        try await watchUploads()
        StubServer.mode = .down
        for minute in stride(from: 10.0, through: 1, by: -1) { collect(minute) }
        StubServer.mode = .up
        try await syncAll()
        assertServer([5, 10, 15, 20])
        let stored = rows()
        for row in stored {
            row.watchAdjustedValue = 100
            row.adjustedValue = 150
        }
        nightscout.replaceBgReadingsInNightscout(bgReadings: stored)
        try await settle()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [5, 10, 15, 20])
        XCTAssertEqual(StubServer.nightscout.values.compactMap { ($0.json["sgv"] as? NSNumber)?.intValue }, [150, 150, 150, 150])
        // A manual handoff: the Watch delivers its own adjusted value.
        let manual = ownRow(50)
        manual.valueIsFromWatch = true
        manual.watchNightscoutOwned = true
        manual.watchAdjustedValue = 100
        nightscout.replaceBgReadingsInNightscout(bgReadings: [manual])
        try await phoneUploads()
        XCTAssertFalse(StubServer.nightscout.keys.contains(minutesAgo(50)))
    }

    /// The history is rebuilt with five-minute readings, and shows other ones than Nightscout has.
    func testARebuiltHistoryReplacesWhatWasSent() async throws {
        for minute in stride(from: 20.0, through: 1, by: -1) { collect(minute) }
        try await watchUploads()
        try await syncAll()
        assertServer([5, 10, 15, 20])
        let shown: Set<Double> = [3, 8, 13, 18]
        let stored = rows()
        for row in stored { row.isSuppressedByFiveMinuteCadence = !shown.contains(minutes([row.timeStamp])[0]) }
        // The newest one is left to the normal upload.
        nightscout.replaceBgReadingsInNightscout(bgReadings: stored.filter { !$0.isSuppressedByFiveMinuteCadence && $0.timeStamp < minutesAgo(3.5) },
                                                 bgReadingsToDelete: stored.filter(\.isSuppressedByFiveMinuteCadence))
        try await phoneUploads()
        XCTAssertTrue(shown.isSubset(of: minutes(StubServer.nightscout.keys)))
        XCTAssertEqual(Set(minutes(rows().filter(\.watchNightscoutOwned).map(\.timeStamp))), shown, "the others were deleted")
    }

    /// Without the mode, every upload is the same as before: one request, and only a duplicate is sent again one by one.
    func testOtherReadingsAreUploadedAsBefore() async throws {
        for kind in ["iPhone", "manual", "recovered"] {
            try startOver()
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(60)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
            if kind == "manual" {
                XCTAssertEqual(importOnPhone([30.0, 20, 10].map {
                    DirectWatchBgReading(id: "manual-\($0)", physicalSensorSessionId: "session", timeStamp: minutesAgo($0), mgDl: 100,
                                         overlapWindow: 30, watchCollectedAt: minutesAgo($0))
                }).count, 3)
                XCTAssertTrue(rows().allSatisfy { !$0.isAutomaticWatchReading && $0.valueIsFromWatch })
            } else {
                for minute in [30.0, 20, 10] { _ = ownRow(minute, isLive: kind == "iPhone") }
                XCTAssertTrue(core.saveChangesSynchronously())
            }
            // The import starts the uploads itself.
            if kind == "manual" { try await settle() } else { try await phoneUploads() }
            XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [3], "\(kind) \(StubServer.nightscoutPosts.map { minutes($0.map(\.date)) })")
            XCTAssertTrue(StubServer.nightscoutPosts.flatMap { $0 }.allSatisfy(\.hasID), kind)
            XCTAssertEqual(StubServer.sharePosts.map(\.count), [3], kind)
            // The answer was lost: Dexcom Share refuses the whole request.
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
            defaults.removeObject(forKey: "dexcomShareDirectWatchBackfillReceipts")
            try await phoneUploads()
            XCTAssertEqual(StubServer.sharePosts.map(\.count), [3, 3, 1, 1, 1], kind)
            XCTAssertTrue(Self.stateKeys.allSatisfy { defaults.object(forKey: $0) == nil }, "nothing extra is saved")
        }
    }

    /// The iPhone recovered a reading itself, then the Watch delivers its live copy of the same minute. It stays the iPhone's.
    func testAReadingTheIPhoneRecoveredFirst() async throws {
        for (watchSent, isAdjusted, hasEnded) in [(true, false, false), (false, false, false), (true, true, false), (true, false, true)] {
            try startOver()
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(60)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
            let row = ownRow(20.1, isLive: false)
            XCTAssertTrue(core.saveChangesSynchronously())
            StubServer.mode = watchSent ? .up : .down
            collect(20)
            try await watchUploads()
            StubServer.mode = .up
            if isAdjusted { readings[0].watchAdjustment = .init(adjustedValue: 110, offsetInMgDl: nil) }
            if hasEnded {
                // The import for a sensor that was stopped.
                _ = try RootApplicationCoordinator.insertEarlierWatchReadings(readings.map(watch.forPhone), sensorID: sensor.id, deviceName: "test",
                                                                              receivedAt: Date(), context: core.mainManagedObjectContext)
                XCTAssertTrue(core.saveChangesSynchronously())
            } else {
                try await syncAll()
            }
            try await phoneUploads()
            XCTAssertEqual(row.watchAdjustedValue != nil, isAdjusted)
            XCTAssertFalse(row.isAutomaticWatchReading)
            XCTAssertEqual([row.watchNightscoutOwned, row.watchDexcomShareOwned], [watchSent, watchSent])
            for dates in [Array(StubServer.nightscout.keys), Array(StubServer.share)] {
                XCTAssertEqual(minutes(dates).map { ($0 * 10).rounded() / 10 }, [watchSent ? 20 : 20.1], "once, and not a few seconds apart")
            }
        }
    }

    /// The iPhone stores a reading each minute, but uploads one in five. The last ones before the Watch took over were not sent.
    func testNoGapAfterTheLastUploadOfTheIPhone() async throws {
        for minute in stride(from: 80.0, through: 61, by: -1) { _ = ownRow(minute) }
        XCTAssertTrue(core.saveChangesSynchronously())
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(64)
        defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(64)
        StubServer.mode = .down
        for minute in stride(from: 60.0, through: 41, by: -1) { collect(minute) }
        StubServer.mode = .up
        try await syncAll()
        assertServer([44, 49, 54, 59])
    }

    /// Dexcom Share gets one reading per request. What happens during a request counts for the next one.
    func testDexcomShareChoosesAgainBeforeEachRequest() async throws {
        defaults.nightscoutEnabled = false
        let waiting = [30.0, 25, 20, 10].map(automaticRow)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.duringNextPost {
            waiting[1].watchDexcomShareOwned = true
            waiting[2].isSuppressedByFiveMinuteCadence = true
            self.automaticRow(12).watchDexcomShareOwned = true
        }
        try await phoneUploads()
        XCTAssertEqual(StubServer.sharePosts.map(minutes), [[30]])
        // The login has expired, and the same news arrives before it is renewed.
        try startOver()
        let late = automaticRow(30)
        automaticRow(20)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.expireShareSession()
        StubServer.duringNextPost { late.watchDexcomShareOwned = true }
        try await phoneUploads()
        XCTAssertEqual(StubServer.sharePosts.map(minutes), [[20]])
        // Or the user changes the adjustment.
        try startOver()
        let changed = automaticRow(30)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.expireShareSession()
        StubServer.duringNextPost { changed.calculatedValue = 65 }
        try await phoneUploads()
        XCTAssertEqual(StubServer.shareValues, [65])
        XCTAssertTrue(changed.watchDexcomShareOwned)
    }

    /// The settings change, and the app ends before it can react to that.
    func testAnotherDestinationIsNoticedAfterARelaunch() async throws {
        for minute in [30.0, 20] { collect(minute) }
        try await syncAll()
        try await phoneUploads()
        assertServer([20, 30])
        (phone, nightscout, share) = (nil, nil, nil)
        try await Task.sleep(for: .milliseconds(100))
        defaults.nightscoutUrl = "https://second.invalid"
        defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
        StubServer.reset()
        startPhone()
        try await phoneUploads()
        assertServer([20, 30])
        for key in Self.stateKeys {
            let state = String(decoding: try XCTUnwrap(defaults.data(forKey: key)), as: UTF8.self)
            XCTAssertFalse(state.contains("second"), "no address or account in readable form")
        }
    }

    func testAnotherDestinationIsNoticedLaterWhenTheRowsCannotBeSaved() throws {
        func chosen(_ destination: String) -> [Double] {
            minutes(accessor.automaticReadingsToUpload(to: .nightscout, destination: destination, since: minutesAgo(60), lastUpload: nil, minutesApart: 4.75).map(\.timeStamp))
        }
        remember("first")
        automaticRow(20).watchNightscoutOwned = true
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertEqual(chosen("first"), [])
        let state = defaults.data(forKey: Self.stateKeys[0])
        let broken = ownRow(30)
        broken.setPrimitiveValue(nil, forKey: "timeStamp")
        XCTAssertEqual(chosen("second"), [])
        XCTAssertEqual(defaults.data(forKey: Self.stateKeys[0]), state)
        core.mainManagedObjectContext.delete(broken)
        XCTAssertEqual(chosen("second"), [20])
    }

    /// The iPhone's last upload went to the old account. The new one has neither that reading nor the one of the Watch near it.
    func testTheLastUploadToAnotherAccountIsNoNeighbour() async throws {
        automaticRow(18)
        XCTAssertTrue(core.saveChangesSynchronously())
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(20)
        defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(20)
        try await phoneUploads()
        assertServer([])
        defaults.nightscoutUrl = "https://second.invalid"
        defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
        try await settle()
        try await phoneUploads()
        assertServer([18])
    }

    /// Left out because the iPhone had just sent one. That stays so while the iPhone goes on.
    func testAReadingThatWasLeftOutStaysLeftOut() async throws {
        automaticRow(38)
        automaticRow(32)
        XCTAssertTrue(core.saveChangesSynchronously())
        for (last, expected) in [(40.0, [32.0]), (30, []), (25, []), (20, []), (15, [])] {
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(last)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(last)
            for service in [DirectWatchUploadService.nightscout, .dexcomShare] {
                XCTAssertEqual(minutes(accessor.automaticReadingsToUpload(
                    to: service, destination: "test", since: minutesAgo(60),
                    lastUpload: service == .nightscout ? defaults.timeStampLatestNightscoutUploadedBgReading : defaults.timeStampLatestDexcomShareUploadedBgReading,
                    minutesApart: 4.75).map(\.timeStamp)), expected, "\(service), last upload \(last)")
            }
        }
    }

    /// The Watch takes over for a few minutes between two uploads of the iPhone. Nothing is missing there.
    func testAShortHandoffBetweenTwoUploadsAddsNothing() async throws {
        for isFrequent in [false, true] {
            try startOver()
            StubServer.reset()
            defaults.storeFrequentReadingsInNightscout = isFrequent
            (defaults.timeStampLatestNightscoutUploadedBgReading, defaults.timeStampLatestDexcomShareUploadedBgReading) = (nil, nil)
            // From an earlier handoff: only since then are the uploads of the iPhone recorded.
            XCTAssertTrue(nightscout.checkAutomaticDestination() && share.checkAutomaticDestination())
            let earlier = automaticRow(60)
            (earlier.watchNightscoutOwned, earlier.watchDexcomShareOwned) = (true, true)
            for (last, watch) in [(45.0, []), (40, []), (35, [39.0, 38, 37, 36]), (30, []), (25, [])] {
                watch.forEach { automaticRow($0) }
                XCTAssertTrue(core.saveChangesSynchronously())
                try await phoneSends(last)
            }
            XCTAssertEqual(minutes(StubServer.nightscout.keys), isFrequent ? [36, 37, 38, 39] : [])
            XCTAssertEqual(minutes(StubServer.share), [])
        }
    }

    /// The uploads of the iPhone failed for a while, and its last upload then jumps ahead. What the Watch has fills the gap.
    func testAJumpOfTheLastUploadLeavesNoGap() async throws {
        for minute in stride(from: 39.0, through: 26, by: -1) { automaticRow(minute) }
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.mode = .down
        for last in [45.0, 40] { try await phoneSends(last) }
        StubServer.mode = .up
        for last in [25.0, 20] { try await phoneSends(last) }
        assertServer([30, 35])
    }

    /// The iPhone has uploaded its own reading of that time, and looks at the ones of the Watch.
    private func phoneSends(_ minute: Double) async throws {
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(minute)
        defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(minute)
        try await phoneUploads()
    }

    /// The user deletes one reading and hides another while Nightscout gets both.
    func testAReadingThatIsRemovedDuringItsRequestIsRemovedFromNightscout() async throws {
        defaults.uploadReadingstoDexcomShare = false
        let sent = [30.0, 20, 10].map(automaticRow)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.duringNextPost {
            self.core.mainManagedObjectContext.delete(sent[0])
            sent[1].isSuppressedByFiveMinuteCadence = true
            _ = self.core.saveChangesSynchronously()
        }
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [3])
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [10])
        XCTAssertFalse(sent[1].watchNightscoutOwned)
    }

    /// The Watch had sent it, too, and Nightscout got the correction before the slow request of the iPhone with the old value.
    func testAReadingThatChangesDuringItsRequestIsSentAgain() async throws {
        defaults.uploadReadingstoDexcomShare = false
        let row = automaticRow(10)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.duringNextPost {
            row.watchNightscoutOwned = true
            row.calculatedValue = 120
            _ = self.core.saveChangesSynchronously()
        }
        for _ in 0..<2 { try await phoneUploads() }
        XCTAssertEqual(StubServer.nightscout.values.map { $0.json["sgv"] as? Int }, [120])
        XCTAssertTrue(row.watchNightscoutOwned)
        XCTAssertEqual(StubServer.nightscoutPosts.count, 2)
        // Two that are close together, and then the user turns off frequent uploads.
        defaults.storeFrequentReadingsInNightscout = true
        let pair = [automaticRow(31), automaticRow(30)]
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.duringNextPost {
            pair.forEach { $0.calculatedValue = 130 }
            _ = self.core.saveChangesSynchronously()
            self.defaults.storeFrequentReadingsInNightscout = false
        }
        for _ in 0..<2 { try await phoneUploads() }
        XCTAssertEqual(StubServer.nightscout.mapValues { $0.json["sgv"] as? Int }, [minutesAgo(31): 130, minutesAgo(30): 130, minutesAgo(10): 120])
    }

    /// The general settings of the Watch can arrive before those of the automatic handoff.
    func testAnotherDestinationInAGeneralMessageIsNoticed() throws {
        func general() throws -> [String: Any] {
            DirectWatchSettings.advanceRevision()
            let encoder = JSONEncoder()
            return [DirectWatchUploadSettings.nightscoutConfigurationKey:
                        try encoder.encode(DirectWatchPhoneSettings.nightscoutConfiguration(defaults, cloudUploadEnabled: false).0),
                    DirectWatchUploadSettings.dexcomShareConfigurationKey:
                        try encoder.encode(DirectWatchPhoneSettings.dexcomShareConfiguration(defaults, cloudUploadEnabled: false).0)]
        }
        XCTAssertFalse(watch.hasOtherDestination(than: try general()))
        XCTAssertFalse(watch.hasOtherDestination(than: [:]))
        defaults.nightscoutUrl = "https://second.invalid"
        XCTAssertTrue(watch.hasOtherDestination(than: try general()))
        // The revision of that message counts at once. Without its settings, neither service is ready.
        XCTAssertEqual(watch.singleLinkReadyServices(revision: defaults.double(forKey: DirectWatchSettings.revisionKey)), [])
        sendSettings()
        XCTAssertFalse(watch.hasOtherDestination(than: try general()))
        defaults.dexcomShareAccountName = "other-\(UUID().uuidString)"
        XCTAssertTrue(watch.hasOtherDestination(than: try general()))
        sendSettings()
        XCTAssertEqual(watch.singleLinkReadyServices(revision: defaults.double(forKey: DirectWatchSettings.revisionKey)), [.nightscout, .dexcomShare])
    }

    /// Apple Health gets a limited number at once, and its position then moves past the ones that were left out.
    func testAutomaticReadingsTakeNoPlaceOfOthers() {
        for minute in [50.0, 40, 30] { ownRow(minute) }
        for minute in [20.0, 10] { automaticRow(minute) }
        let snapshots = accessor.getLatestBgReadingSnapshots(limit: 3, fromDate: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false,
                                                             includingAutomatic: false)
        XCTAssertEqual(minutes(snapshots.map(\.timeStamp)), [30, 40, 50])
    }

    /// The user stopped the sensor on the iPhone before the Watch delivered its last readings.
    func testTheLastReadingsOfAStoppedSensorAreSavedWithoutAnotherSensor() async throws {
        let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let profile = DirectWatchLibre2Profile(
            binding: .init(watchID: "watch", deviceID: "TESTSERIAL", sensorSessionID: sensor.id), sensorStartDate: sensor.startDate, sensorUID: uid,
            patchInfo: Data(repeating: 1, count: 6), advertisementName: "ABBOTTTESTSERIAL", unlockCode: 42, unlockCounter: 0,
            nonFixedSlopeEnabled: false, webOOPEnabled: true,
            parameters: Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 0, offset_offset: 0,
                isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "TESTSERIAL"))
        let handoff = DirectWatchAutoHandoffPhone(directory: directory, numbers: .init(directory: directory))
        handoff.readSensor = { .ready(profile) }
        handoff.setOn(true)
        handoff.readSensorTime = { [unowned self] id in
            try SensorsAccessor.sensor(id: id, in: core.mainManagedObjectContext).map { ($0.startDate, $0.endDate) }
        }
        let late = (1...12).map { minute in
            DirectWatchBgReading(id: profile.readingIDPrefix + "\(5_000 - minute)", physicalSensorSessionId: profile.physicalSensorSessionId,
                                 timeStamp: minutesAgo(Double(minute) + 10), mgDl: 100, overlapWindow: 30,
                                 watchCollectedAt: minutesAgo(Double(minute) + 10), isAutomatic: true)
        }
        phone = RootApplicationCoordinator(importingWith: core, activeSensor: nil, nightscout: nightscout, dexcomShare: share,
                                           postProcessing: BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil,
                                                                                   readSavedWatchCollectionHandover: { nil }))
        XCTAssertTrue(phone.importEarlierSensorReadings(late, autoHandoff: handoff).saved.isEmpty, "it has not ended")
        sensor.endDate = minutesAgo(5)
        defaults.useFiveMinuteReadings = true
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertEqual(Set(phone.importEarlierSensorReadings(late, autoHandoff: handoff).saved), Set(late.map(\.id)))
        XCTAssertEqual(rows().count, 12)
        XCTAssertTrue(rows().allSatisfy { $0.sensor == sensor && $0.isAutomaticWatchReading })
        XCTAssertEqual(minutes(rows().filter { !$0.isSuppressedByFiveMinuteCadence }.map(\.timeStamp)), [12, 17, 22])
        // The import starts the uploads itself.
        try await settle()
        assertServer([12, 17, 22])
    }

    /// The Watch still has readings of an earlier manual handoff while it sends automatic ones.
    func testManualAndAutomaticReadingsInOneMessageAreBothSaved() async throws {
        var all = [20.0, 15, 10].map {
            DirectWatchBgReading(id: "test-\($0)", physicalSensorSessionId: "session", timeStamp: minutesAgo($0), mgDl: 100, overlapWindow: 30,
                                 watchCollectedAt: minutesAgo($0), isAutomatic: $0 == 20 ? nil : true)
        }
        func batch(_ readings: [DirectWatchBgReading]) -> DirectWatchImportBatch? {
            .init(readings: readings, source: .init(transmitterType: .Libre2, deviceName: "test"), historyOnly: false)
        }
        func batches() -> [DirectWatchImportBatch] {
            RootApplicationCoordinator.importBatches(all, configured: nil, automatic: {
                let automatic = all.filter { $0.isAutomatic == true }
                return automatic.isEmpty ? nil : batch(automatic)
            }, manual: batch)
        }
        let saved = batches().flatMap { phone.persistWatchReadings($0, sensor: sensor, coreDataManager: core, bgReadingsAccessor: accessor) }
        XCTAssertEqual(Set(saved), Set(all.map(\.id)))
        XCTAssertEqual(minutes(rows().filter(\.isAutomaticWatchReading).map(\.timeStamp)), [10, 15])
        XCTAssertEqual(rows().count, 3)
        XCTAssertEqual(RootApplicationCoordinator.importBatches(all, configured: batch([all[0]]), automatic: { batch(all) }, manual: batch).count, 1)
        all.removeFirst()
        XCTAssertEqual(batches().count, 1)
        all = []
        XCTAssertEqual(batches().count, 1, "a manual handoff also decides on an empty message")
        try await settle()
    }

    /// 12:05 was deleted. The next processing shows another reading there, as it always did for a manual handoff.
    func testADeletedReadingIsReplacedForAManualHandoff() throws {
        for isAutomatic in [false, true] {
            try startOver()
            defaults.useFiveMinuteReadings = true
            for minute in 5...30 where minute != 20 {
                let row = isAutomatic ? automaticRow(Double(minute)) : ownRow(Double(minute))
                row.valueIsFromWatch = true
                row.isSuppressedByFiveMinuteCadence = !minute.isMultiple(of: 5)
            }
            XCTAssertTrue(core.saveChangesSynchronously())
            BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil, readSavedWatchCollectionHandover: { nil })
                .processLatestReadings(previousVisibleReadingTimeStamp: nil)
            let visible = minutes(rows().filter { !$0.isSuppressedByFiveMinuteCadence }.map(\.timeStamp))
            XCTAssertEqual(visible.contains(19), !isAutomatic, "\(visible)")
            XCTAssertEqual(visible.contains(15), isAutomatic, "\(visible)")
        }
    }

    func testTheSpacingBetweenAutomaticAndOtherReadings() throws {
        func chosen(_ build: () -> Void, lastUpload: Date? = nil) throws -> [Double] {
            try startOver()
            remember("test")
            build()
            XCTAssertTrue(core.saveChangesSynchronously())
            return minutes(accessor.automaticReadingsToUpload(to: .nightscout, destination: "test", since: minutesAgo(60), lastUpload: lastUpload, minutesApart: 4.75).map(\.timeStamp))
        }
        func ten() { for minute in 1...10 { automaticRow(Double(minute)) } }
        XCTAssertEqual(try chosen(ten), [5, 10])
        XCTAssertEqual(try chosen { ten(); automaticRow(12).watchNightscoutOwned = true }, [2, 7])
        XCTAssertEqual(try chosen {
            ten()
            let row = automaticRow(12)
            (row.watchNightscoutOwned, row.isSuppressedByFiveMinuteCadence) = (true, true)
        }, [2, 7], "Nightscout has it")
        XCTAssertEqual(try chosen { ten(); _ = ownRow(12) }, [5, 10], "not known to be sent")
        XCTAssertEqual(try chosen { for minute in 1...10 { automaticRow(Double(minute)).watchNightscoutOwned = minute == 8 } }, [3], "9 and 10 are just before it")
        XCTAssertEqual(try chosen(ten, lastUpload: minutesAgo(5)), [10])
        XCTAssertEqual(try chosen {
            _ = ownRow(3)
            automaticRow(9).isSuppressedByFiveMinuteCadence = true
            automaticRow(20).watchNightscoutOwned = true
        }, [])
    }

    func testTwoDaysWithoutTheIPhone() async throws {
        StubServer.mode = .down
        for minute in stride(from: 2 * 24 * 60.0, through: 5, by: -5) { collect(minute) }
        try await watchUploads()
        StubServer.mode = .up
        defaults.timeStampLatestNightscoutUploadedBgReading = now
        defaults.timeStampLatestDexcomShareUploadedBgReading = now
        try await syncAll()
        try await phoneUploads()
        assertServer(Array(stride(from: 5.0, through: 2 * 24 * 60, by: 5)), shareExpected: Array(stride(from: 5.0, through: 475, by: 5)))
    }

    /// The Watch sends the first half, and the iPhone the rest, with readings of its own just before.
    func testTheFiveMinuteSettingAcrossBothDevices() async throws {
        for useFiveMinutes in [false, true] {
            StubServer.reset()
            defaults.useFiveMinuteReadings = useFiveMinutes
            sendSettings()
            (readings, pending) = ([], [])
            let offset = useFiveMinutes ? 0.0 : 200
            for minute in 91...93 {
                let row = BgReading(timeStamp: minutesAgo(Double(minute) + offset), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                                    nsManagedObjectContext: core.mainManagedObjectContext)
                row.calculatedValue = 100
                row.phoneCollectedLive = true
                row.isSuppressedByFiveMinuteCadence = useFiveMinutes && minute != 92
            }
            XCTAssertTrue(core.saveChangesSynchronously())
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(91 + offset)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(91 + offset)
            for minute in stride(from: 90.0, through: 46, by: -1) { collect(minute + offset) }
            try await watchUploads()
            StubServer.mode = .down
            for minute in stride(from: 45.0, through: 1, by: -1) { collect(minute + offset) }
            try await watchUploads()
            StubServer.mode = .up
            try await syncAll()
            try await phoneUploads()
            for (name, dates) in [("Nightscout", minutes(StubServer.nightscout.keys)), ("Dexcom Share", minutes(StubServer.share))] {
                let gaps = zip(dates.dropFirst(), dates).map { $0 - $1 }
                XCTAssertGreaterThan(dates.count, 14, name)
                XCTAssertTrue(gaps.allSatisfy { (4.75...9.75).contains($0) }, "\(name), five minutes \(useFiveMinutes): \(dates)")
            }
        }
    }

    /// The newest reading often arrives first, through another channel. What is already shown stays, also after older ones arrive.
    func testVisibleReadingsStayVisibleWhenOlderOnesArrive() async throws {
        defaults.useFiveMinuteReadings = true
        sendSettings()
        StubServer.mode = .down
        for minute in stride(from: 60.0, through: 1, by: -1) { collect(minute) }
        func visible() -> [Double] {
            minutes(accessor.getBgReadings(from: minutesAgo(70), to: now, on: core.mainManagedObjectContext).map(\.timeStamp))
        }
        for newest in [["test-1.0"], ["test-14.0", "test-13.0"]] {
            let first = readings.filter { newest.contains($0.id) }.map { watch.forPhone($0) }
            confirm(try importOnPhone(try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(first))))
        }
        let before = visible()
        XCTAssertEqual(before, [1, 14])
        StubServer.mode = .up
        try await syncAll()
        try await phoneUploads()
        let after = visible()
        XCTAssertTrue(Set(after).isSuperset(of: before), "\(after)")
        XCTAssertTrue(zip(after.dropFirst(), after).allSatisfy { (4.75...9.75).contains($0 - $1) }, "\(after)")
        assertServer(after)
    }

    func testReadingsAreHeldBackWhileTheIPhoneAnswers() async throws {
        // Far ahead, so that a slow run doesn't reach the end of the wait.
        collect(10, isReachable: true, at: .now + 30 * 60)
        try await settle()
        XCTAssertEqual(StubServer.requests, 0)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 1, "it is only later, in case the iPhone doesn't answer")
        try await syncAll()
        assertServer([10])
        XCTAssertTrue(StubServer.nightscoutPosts.flatMap { $0 }.allSatisfy { !$0.hasID }, "sent by the iPhone")
    }

    /// Both devices recover the same minutes with other times. The Watch never sends its copy, and the iPhone keeps its own.
    func testHistoryIsOnlyUploadedByTheIPhone() async throws {
        let own = BgReading(timeStamp: minutesAgo(20.1), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                            nsManagedObjectContext: core.mainManagedObjectContext)
        own.calculatedValue = 100
        own.phoneCollectedLive = false
        XCTAssertTrue(core.saveChangesSynchronously())
        for minute in [30.0, 20] { collect(minute, isHistory: true) }
        try await watchUploads()
        XCTAssertEqual(StubServer.requests, 0)
        try await syncAll()
        try await phoneUploads()
        XCTAssertFalse(own.watchNightscoutOwned)
        XCTAssertEqual(minutes(StubServer.nightscout.keys).map { ($0 * 10).rounded() / 10 }, [20.1, 30])
    }

    /// Without the mode, the queue holds and sends what it did before.
    func testOtherQueuedReadingsAreUnchanged() async throws {
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(20)
        let rows = [30.0, 10].map { minute -> BgReading in
            let row = BgReading(timeStamp: minutesAgo(minute), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                                nsManagedObjectContext: core.mainManagedObjectContext)
            row.calculatedValue = 100
            return row
        }
        nightscout.uploadRecoveredDexcomReadings(rows)
        let queue = try XCTUnwrap(defaults.dictionary(forKey: NightscoutSyncManager.historicalBgQueueKey)?["entries"] as? [[String: Any]])
        XCTAssertTrue(queue.allSatisfy { Set($0.keys) == ["timestamp", "payload", "obeysUploadSchedule"] })
        try await settle()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [30], "the newer one waits for the normal upload")
        XCTAssertTrue(rows.allSatisfy { !$0.watchNightscoutOwned })
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [10, 30])
        XCTAssertTrue(try XCTUnwrap(StubServer.nightscoutPosts.first { $0.contains { $0.date == minutesAgo(10) } }).allSatisfy(\.hasID), "the normal upload")
    }

    func testAppleHealthKeepsAutomaticReadingsUntilTheyAreStored() throws {
        let keys = [UserDefaults.Key.timeStampLatestHealthKitStoreBgReading, .storeReadingsInHealthkit, .storeReadingsInHealthkitAuthorized, .storeFrequentReadingsInHealthKit].map(\.rawValue)
        let before = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { before.forEach { defaults.set($0.1, forKey: $0.0) } }
        defaults.storeFrequentReadingsInHealthKit = false
        let rows = (0..<20).map { automaticRow(Double($0)) }
        let own = ownRow(30)
        XCTAssertTrue(core.saveChangesSynchronously())
        let manager = HealthKitManager(coreDataManager: core, healthStore: TestHealthStore())
        func waiting() -> Set<String> { Set((defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys) }
        defaults.storeReadingsInHealthkit = false
        manager.takeOverWatchReadings(rows)
        XCTAssertTrue(waiting().isEmpty)
        defaults.storeReadingsInHealthkit = true
        manager.healthKitInitialized = true
        // Also what is newer than everything that Apple Health has.
        defaults.timeStampLatestHealthKitStoreBgReading = minutesAgo(9.5)
        manager.takeOverWatchReadings(rows + [own])
        XCTAssertEqual(waiting(), Set(rows.map(\.id)))

        let snapshots = accessor.getLatestBgReadingSnapshots(limit: nil, fromDate: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)
            .filter(\.isAutomaticWatchReading)
        func chosen(_ snapshots: [BgReadingSnapshot], stored: [BgReading]) -> [Double] {
            minutes(manager.automaticReadingsToStore(snapshots, stored: stored.map { ($0.id, $0.timeStamp, 100) }).map(\.timeStamp))
        }
        // Nothing is stored yet, and saving the chosen one can fail.
        XCTAssertEqual(chosen(snapshots.filter { $0.timeStamp >= minutesAgo(4) }, stored: []), [4])
        XCTAssertEqual(waiting(), Set(rows.map(\.id)))
        // The newest one arrived first and is stored. None of the others may be lost because of it.
        XCTAssertEqual(chosen(snapshots.filter { $0.timeStamp >= minutesAgo(5) }, stored: [rows[0]]), [5])
        XCTAssertEqual(waiting(), Set((5..<20).map { rows[$0].id }), "the stored one and those that are too close don't wait any more")
        rows[10].isSuppressedByFiveMinuteCadence = true
        XCTAssertEqual(chosen(snapshots.filter { (minutesAgo(12)...minutesAgo(8)).contains($0.timeStamp) }, stored: [rows[10]]), [12], "a hidden one is being removed")
        defaults.storeFrequentReadingsInHealthKit = true
        XCTAssertEqual(chosen(snapshots.filter { $0.timeStamp <= minutesAgo(17) }, stored: []), [17, 18, 19])
        defaults.storeFrequentReadingsInHealthKit = false
        XCTAssertEqual(chosen(snapshots.filter { (minutesAgo(18)...minutesAgo(14)).contains($0.timeStamp) }, stored: [rows[19]]), [14], "far enough from the stored one")
        // It is turned off during the query.
        let last = snapshots.filter { $0.timeStamp == minutesAgo(14) }
        for turnOff in [{ self.defaults.storeReadingsInHealthkit = false }, { manager.healthKitInitialized = false }] {
            turnOff()
            XCTAssertEqual(chosen(last, stored: []), [])
            XCTAssertTrue(waiting().contains(rows[14].id))
            defaults.storeReadingsInHealthkit = true
            manager.healthKitInitialized = true
        }
        // Turned on again: also what is older than the last one of the normal storage. What Apple Health has is not written again.
        defaults.removeObject(forKey: "pendingHealthKitReplacements")
        defaults.timeStampLatestHealthKitStoreBgReading = now
        rows[15].calculatedValue = 120
        XCTAssertTrue(core.saveChangesSynchronously())
        manager.takeOverMissedWatchReadings()
        // The hidden one was next to a chosen one. The next pass doesn't find it any more.
        XCTAssertEqual(waiting().subtracting([rows[10].id]), Set(rows.indices.filter { $0 != 10 }.map { rows[$0].id }))
        XCTAssertEqual(chosen(snapshots.filter { (minutesAgo(15)...minutesAgo(14)).contains($0.timeStamp) }, stored: [rows[14], rows[15]]), [15], "only the changed value")
        XCTAssertFalse(waiting().contains(rows[14].id))
    }

    /// The authorization came back while the app wasn't running.
    func testAppleHealthGetsRecentAutomaticReadingsAfterALaunch() async throws {
        let keys = [UserDefaults.Key.timeStampLatestHealthKitStoreBgReading, .storeReadingsInHealthkit, .storeReadingsInHealthkitAuthorized].map(\.rawValue)
        let before = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { before.forEach { defaults.set($0.1, forKey: $0.0) } }
        let row = automaticRow(10)
        _ = ownRow(20)
        // Newer, but it arrived before that, so Apple Health had it.
        automaticRow(5).watchReceivedAt = minutesAgo(4)
        // The Watch sent it late.
        let old = automaticRow(8 * 24 * 60)
        row.watchReceivedAt = old.watchReceivedAt
        XCTAssertTrue(core.saveChangesSynchronously())
        let both = [row.id, old.id].sorted()
        defaults.storeReadingsInHealthkit = true
        defaults.timeStampLatestHealthKitStoreBgReading = now
        for (isInitialized, expected) in [(false, []), (true, both), (true, [])] {
            defaults.removeObject(forKey: "pendingHealthKitReplacements")
            let manager = HealthKitManager(coreDataManager: core, healthStore: TestHealthStore(), isInitialized: isInitialized)
            if !isInitialized { manager.takeOverWatchReadings([row]) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual((defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys.sorted(), expected,
                           "once, because the user can delete it in Apple Health")
            withExtendedLifetime(manager) {}
        }
        // After a failed fetch they are still missed. The normal storage tries again.
        let manager = HealthKitManager(coreDataManager: core, healthStore: TestHealthStore(), isInitialized: false)
        manager.takeOverWatchReadings([row])
        manager.healthKitInitialized = true
        manager.storeBgReadings()
        XCTAssertEqual((defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys.sorted(), both)
    }

    func testAppleHealthGetsAReadingOnceAlsoAfterAFailedSave() async throws {
        let keys = [UserDefaults.Key.timeStampLatestHealthKitStoreBgReading, .storeReadingsInHealthkit, .storeReadingsInHealthkitAuthorized].map(\.rawValue)
        let before = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { before.forEach { defaults.set($0.1, forKey: $0.0) } }
        defaults.storeReadingsInHealthkit = true
        let health = HealthKitManager(coreDataManager: core, healthStore: TestHealthStore(), isInitialized: true)
        func waiting() -> [String] { (defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys.sorted() }
        phone = RootApplicationCoordinator(importingWith: core, activeSensor: sensor, nightscout: nightscout, dexcomShare: share,
                                           postProcessing: BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil,
                                                                                   readSavedWatchCollectionHandover: { nil }), healthKit: health)
        collect(40)
        XCTAssertEqual(importOnPhone(readings).count, 1)
        let first = try XCTUnwrap(rows().first).id
        XCTAssertEqual(waiting(), [first])
        XCTAssertTrue(health.automaticReadingsToStore(accessor.getLatestBgReadingSnapshots(
            limit: nil, fromDate: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false), stored: [(first, minutesAgo(40), 100)]).isEmpty)
        collect(10)
        // Without its values it can't be saved, and nothing else can.
        let broken = NSEntityDescription.insertNewObject(forEntityName: "Calibration", into: core.mainManagedObjectContext)
        XCTAssertEqual(importOnPhone(readings), [])
        let id = try XCTUnwrap(rows().first { $0.isAutomaticWatchReading && $0.id != first }).id
        XCTAssertEqual(waiting(), [id])
        health.retryPendingBgReplacements()
        XCTAssertEqual(waiting(), [id], "it isn't saved yet")
        core.mainManagedObjectContext.delete(broken)
        XCTAssertEqual(importOnPhone(readings).count, 2)
        XCTAssertEqual(waiting(), [id])
        // Apple Health has it. When the message arrives again, the user can have deleted it there.
        let snapshots = accessor.getLatestBgReadingSnapshots(limit: nil, fromDate: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)
        XCTAssertTrue(health.automaticReadingsToStore(snapshots, stored: [(id, minutesAgo(10), 100)]).isEmpty)
        XCTAssertEqual(waiting(), [])
        XCTAssertEqual(importOnPhone(readings).count, 2)
        XCTAssertEqual(waiting(), [])
        try await settle()
    }

    /// The app only allows an adjustment for a Libre 2 with this setting.
    private func addLibre2() {
        let libre2 = Libre2(address: "test", name: "test", alias: nil, nsManagedObjectContext: core.mainManagedObjectContext)
        libre2.blePeripheral.webOOPEnabled = true
        libre2.blePeripheral.shouldconnect = true
        XCTAssertTrue(core.saveChangesSynchronously())
    }

    private func apply(offset: Double?, from start: Date, _ manager: BgPostProcessingManager) -> Bool {
        manager.applyPostProcessing(enableGlucoseAdjustment: offset != nil, enableCurveAdjustment: false, slope: 1, intercept: offset, adjustmentShapeType: .neutral,
                                    applyFromTimeStamp: start, isBasicAdjustment: false, enteredBgValue: nil, sourceCalculatedValue: nil, enableSmoothing: false,
                                    useFiveMinuteReadings: false, smoothingPeriodInMinutes: ConstantsBgSmoothing.defaultSmoothingPeriodInMinutes,
                                    smoothingStrength: 1, processingStartDateOverride: start)
    }

    /// The Watch adjusted its readings before it heard that the user removed or changed the adjustment. A low must stay a low.
    func testAChangedAdjustmentAlsoCountsForReadingsThatArriveLater() async throws {
        defaults.nightscoutEnabled = false
        defaults.uploadReadingstoDexcomShare = false
        addLibre2()
        for newOffset in [nil, 5.0] {
            try startOver()
            let manager = BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil, readSavedWatchCollectionHandover: { nil })
            phone = RootApplicationCoordinator(importingWith: core, activeSensor: sensor, nightscout: nightscout, dexcomShare: share, postProcessing: manager)
            // The iPhone recovered one of these minutes itself.
            ownRow(3, isLive: false)
            XCTAssertTrue(core.saveChangesSynchronously())
            XCTAssertTrue(apply(offset: 15, from: minutesAgo(120), manager))
            let old = try XCTUnwrap(manager.watchCollectionAdjustment(forSensorID: sensor.id))
            for minute in [90.0, 30, 3, 1] {
                var reading = DirectWatchBgReading(id: "test-\(minute)", physicalSensorSessionId: "session", timeStamp: minutesAgo(minute), mgDl: 65,
                                                   overlapWindow: 30, watchCollectedAt: minutesAgo(minute), isAutomatic: true)
                reading.watchAdjustment = old.result(for: reading)
                XCTAssertEqual(reading.effectiveGlucoseInMgDl, 80)
                readings.insert(reading, at: 0)
            }
            XCTAssertTrue(apply(offset: newOffset, from: minutesAgo(60), manager))
            XCTAssertEqual(importOnPhone(readings).count, 4)
            let values = Dictionary(uniqueKeysWithValues: rows().map { (minutes([$0.timeStamp])[0], $0.baselineValue) })
            let new = 65 + (newOffset ?? 0)
            XCTAssertEqual(values, [90: 80, 30: new, 3: new, 1: new], "the one from before the change keeps its value")
        }
    }

    /// The Watch had already sent them. Followers must not see the old values either.
    func testNightscoutGetsTheNewAdjustmentAlsoForReadingsTheWatchSent() async throws {
        defaults.uploadReadingstoDexcomShare = false
        sendSettings()
        addLibre2()
        let manager = BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil, readSavedWatchCollectionHandover: { nil })
        phone = RootApplicationCoordinator(importingWith: core, activeSensor: sensor, nightscout: nightscout, dexcomShare: share, postProcessing: manager)
        func values() -> [Double: Int] {
            Dictionary(uniqueKeysWithValues: StubServer.nightscout.map { (minutes([$0.key])[0], $0.value.json["sgv"] as? Int ?? 0) })
        }
        XCTAssertTrue(apply(offset: 15, from: minutesAgo(120), manager))
        let old = try XCTUnwrap(manager.watchCollectionAdjustment(forSensorID: sensor.id))
        for minute in [90.0, 20, 15, 10] { collect(minute, adjustment: old) }
        try await watchUploads()
        XCTAssertEqual(values(), [90: 115, 20: 115, 15: 115, 10: 115])
        // These fit between the ones the Watch sent, but must not take their place.
        for minute in [22.0, 17, 12] { collect(minute, isHistory: true, adjustment: old) }
        XCTAssertTrue(apply(offset: nil, from: minutesAgo(60), manager))
        // The same message can arrive twice before the upload.
        let batch = try XCTUnwrap(nextBatch())
        for _ in 0..<2 { XCTAssertEqual(try importOnPhone(batch).count, 7) }
        try await settle()
        try await phoneUploads()
        XCTAssertEqual(values(), [90: 115, 20: 100, 15: 100, 10: 100])
        // One that the iPhone hides must not stay there with the old value.
        defaults.useFiveMinuteReadings = true
        collect(3, adjustment: old)
        try await watchUploads()
        XCTAssertEqual(values()[3], 115)
        ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertFalse(try importOnPhone(XCTUnwrap(nextBatch())).isEmpty)
        try await settle()
        XCTAssertTrue(try XCTUnwrap(rows().first { minutes([$0.timeStamp])[0] == 3 }).isSuppressedByFiveMinuteCadence)
        XCTAssertNil(values()[3])
    }

    /// The user changed the adjustment twice before the readings arrived. Each one gets the adjustment of its own time.
    func testEachReadingGetsTheAdjustmentOfItsTime() async throws {
        defaults.uploadReadingstoDexcomShare = false
        sendSettings()
        addLibre2()
        let manager = BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil, readSavedWatchCollectionHandover: { nil })
        phone = RootApplicationCoordinator(importingWith: core, activeSensor: sensor, nightscout: nightscout, dexcomShare: share, postProcessing: manager)
        XCTAssertTrue(apply(offset: 15, from: minutesAgo(120), manager))
        let old = try XCTUnwrap(manager.watchCollectionAdjustment(forSensorID: sensor.id))
        for minute in [90.0, 40, 30, 10] { collect(minute, adjustment: old) }
        try await watchUploads()
        XCTAssertTrue(apply(offset: 5, from: minutesAgo(60), manager))
        XCTAssertTrue(apply(offset: 10, from: minutesAgo(20), manager))
        try await syncAll()
        let expected = [90.0: 115.0, 40: 105, 30: 105, 10: 110]
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: rows().map { (minutes([$0.timeStamp])[0], $0.baselineValue) }), expected)
        let uploaded = StubServer.nightscout.map { (minutes([$0.key])[0], Double($0.value.json["sgv"] as? Int ?? 0)) }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: uploaded), expected)
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.filter { $0.date == minutesAgo(90) }.count, 1, "its value was right")
    }

    /// After hours without the iPhone, 72 readings with everything that belongs to them are too large for one message.
    func testManyReadingsArriveInMessagesThatAreSmallEnough() throws {
        let all = (0..<300).map { minute -> DirectWatchBgReading in
            let time = minutesAgo(Double(minute)).addingTimeInterval(0.123456)
            return .init(id: "libre2:0102030405060708:\(20_000 - minute)", physicalSensorSessionId: "libre2:0102030405060708:\(UUID().uuidString)", timeStamp: time,
                         mgDl: 123.456789012345, overlapWindow: 30, watchCollectedAt: time, watchBackfilled: false, collectionSessionId: UUID(),
                         watchNightscoutOwned: true, watchDexcomShareOwned: true,
                         watchAdjustment: .init(adjustedValue: 133.456789012345, offsetInMgDl: 10.123456789), isAutomatic: true,
                         uploadDestinations: [String(repeating: "a", count: 64), String(repeating: "b", count: 64)])
        }
        XCTAssertGreaterThan(try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(all.suffix(72))).count * 2, 65_536)
        var waiting = Set(all.map(\.id))
        var messages = 0
        while !waiting.isEmpty, messages < 50 {
            let batch = DirectWatchSingleLinkPolicy.pendingSyncBatch(all, pendingIDs: waiting, deferredIDs: [], preferredSensorID: nil, now: Date())
            let (count, data) = try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(newestFirst: Array(batch), maximumBytes: ConstantsDirectWatch.maximumSyncBatchBytes))
            XCTAssertLessThanOrEqual(data.count, ConstantsDirectWatch.maximumSyncBatchBytes)
            let sent = try JSONDecoder().decode([DirectWatchBgReading].self, from: data)
            XCTAssertEqual(sent.count, count)
            XCTAssertTrue(sent.contains { $0.id == all.last { waiting.contains($0.id) }?.id }, "the oldest one")
            if messages == 0 { XCTAssertTrue(sent.contains(all[0]), "the current one") }
            waiting.subtract(sent.map(\.id))
            messages += 1
        }
        XCTAssertTrue(waiting.isEmpty)
        XCTAssertLessThan(messages, 15)
    }

    /// The newest reading of the Watch, which Nightscout has already.
    func testNightscoutGetsACorrectionOfTheNewestReading() async throws {
        defaults.uploadReadingstoDexcomShare = false
        addLibre2()
        for minute in [20.0, 10] { collect(minute) }
        try await watchUploads()
        try await syncAll()
        XCTAssertTrue(rows().allSatisfy(\.watchNightscoutOwned))
        let manager = BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil, readSavedWatchCollectionHandover: { nil })
        XCTAssertTrue(apply(offset: 15, from: minutesAgo(60), manager))
        try await settle()
        XCTAssertEqual(StubServer.nightscout.mapValues { $0.json["sgv"] as? Int }, [minutesAgo(20): 115, minutesAgo(10): 115])
    }

    /// The user applies a change to the last hour, and the five-minute readings then end with the newest one.
    func testAppleHealthGetsANewestReadingThatBecomesVisible() throws {
        let keys = [UserDefaults.Key.timeStampLatestHealthKitStoreBgReading, .storeReadingsInHealthkit, .storeReadingsInHealthkitAuthorized].map(\.rawValue)
        let before = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { before.forEach { defaults.set($0.1, forKey: $0.0) } }
        defaults.storeReadingsInHealthkit = true
        defaults.useFiveMinuteReadings = true
        let rows = (0...11).map { automaticRow(Double($0)) }
        for row in rows where ![1, 6, 11].contains(minutes([row.timeStamp])[0].rounded()) { row.isSuppressedByFiveMinuteCadence = true }
        XCTAssertTrue(core.saveChangesSynchronously())
        let health = HealthKitManager(coreDataManager: core, healthStore: TestHealthStore(), isInitialized: true)
        defaults.removeObject(forKey: "pendingHealthKitReplacements")
        let manager = BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nil, healthKitManager: health, readSavedWatchCollectionHandover: { nil })
        _ = manager.processBgReadings(processingStartDateOverride: minutesAgo(10), fiveMinuteReadingsStartTimeStampOverride: minutesAgo(10), allowHistoricalDownstreamRewrite: true)
        XCTAssertFalse(rows[0].isSuppressedByFiveMinuteCadence)
        let waiting = Set((defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys)
        XCTAssertEqual(waiting, Set([0, 5, 10].map { rows[$0].id }))
    }

    /// Each stored reading of the iPhone asks again for those of the Watch.
    func testAppleHealthIsAskedOnceAtATime() throws {
        let keys = [UserDefaults.Key.timeStampLatestHealthKitStoreBgReading, .storeReadingsInHealthkit, .storeReadingsInHealthkitAuthorized].map(\.rawValue)
        let before = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { before.forEach { defaults.set($0.1, forKey: $0.0) } }
        defaults.storeReadingsInHealthkit = true
        let store = TestHealthStore()
        let health = HealthKitManager(coreDataManager: core, healthStore: store, isInitialized: true)
        let rows = [automaticRow(20), automaticRow(10)]
        XCTAssertTrue(core.saveChangesSynchronously())
        health.takeOverWatchReadings(rows)
        for _ in 0..<5 { health.retryPendingBgReplacements() }
        XCTAssertEqual(store.queries, 1)
        XCTAssertEqual(Set((defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys), Set(rows.map(\.id)))
    }

    /// The clock was set back, so two minutes of the sensor have the same time.
    func testTwoSensorMinutesWithTheSameTimeAreBothSaved() async throws {
        func reading(_ sensorMinute: Int) -> DirectWatchBgReading {
            .init(id: "libre2:0102030405060708:\(sensorMinute)", physicalSensorSessionId: "session", timeStamp: minutesAgo(10), mgDl: Double(sensorMinute),
                  overlapWindow: 30, watchCollectedAt: minutesAgo(10), isAutomatic: true)
        }
        for batch in [[reading(100)], [reading(101)], [reading(100), reading(101)]] {
            XCTAssertEqual(Set(importOnPhone(batch)), Set(batch.map(\.id)))
        }
        XCTAssertEqual(rows().map(\.rawData).sorted(), [100, 101])
        XCTAssertTrue(rows().allSatisfy { !$0.id.contains("0102030405060708") }, "the id is exported")
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [10])
        XCTAssertEqual(minutes(StubServer.share), [10])
        // The same for the readings of an earlier sensor.
        let result = try XCTUnwrap(RootApplicationCoordinator.insertEarlierWatchReadings([101, 102].map(reading), sensorID: sensor.id, deviceName: "test",
                                                                                          receivedAt: now, context: core.mainManagedObjectContext))
        XCTAssertEqual(result.inserted.map(\.rawData), [102])
        XCTAssertEqual(result.confirmed.count, 2)
        // Any other row with this time is still the same reading.
        try startOver()
        _ = ownRow(10)
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertEqual(importOnPhone([reading(100)]).count, 1)
        XCTAssertEqual(rows().count, 1)
        try await settle()
    }

    /// The iPhone sends newer general settings first. Then the automatic ones are too old, and a service can also fail to save them.
    func testSettingsAreOnlyCompleteWhenTheServicesAcceptedThem() throws {
        func settings() -> DirectWatchMessages.GrantRequest.Settings {
            DirectWatchSettings.advanceRevision()
            return DirectWatchSingleLinkPhoneCoordinator.makeSettings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil),
                                                                      phoneSyncDisabled: false, watchCollectionAdjustment: nil)
        }
        let old = settings()
        _ = watch.receiveSingleLinkUploadConfiguration(settings(), grantSaved: true)
        var received = watch.receiveAutomaticSettings(old, savedRevision: nil)
        XCTAssertFalse(received.isComplete)
        XCTAssertTrue(received.wasRefused)
        let next = settings()
        received = watch.receiveAutomaticSettings(next, savedRevision: old.nightscout.revision)
        XCTAssertTrue(received.isComplete && !received.wasRefused)
        XCTAssertEqual(received.uploadRevision, next.nightscout.revision)
        XCTAssertFalse(watch.receiveAutomaticSettings(old, savedRevision: next.nightscout.revision).wasRefused, "older ones are only left out")
        for service in DirectWatchUploadService.allCases where [.nightscout, .dexcomShare].contains(service) {
            let whole = settings()
            let broken = DirectWatchMessages.GrantRequest.Settings(
                alerts: whole.alerts, nightscout: whole.nightscout, credentials: service == .nightscout ? nil : whole.credentials,
                phoneSyncDisabled: false, dexcomShare: whole.dexcomShare,
                dexcomShareCredentials: service == .dexcomShare ? nil : whole.dexcomShareCredentials, watchCollectionAdjustment: nil)
            XCTAssertTrue(watch.receiveAutomaticSettings(broken, savedRevision: nil).wasRefused, "\(service)")
            XCTAssertTrue(watch.receiveAutomaticSettings(settings(), savedRevision: nil).isComplete)
        }
        // A service that is off has nothing to accept.
        defaults.uploadReadingstoDexcomShare = false
        XCTAssertTrue(watch.receiveAutomaticSettings(settings(), savedRevision: nil).isComplete)
    }

    /// The first readings arrive while the iPhone can't upload. What the Watch sent belongs to the address of that time.
    func testTheAddressIsKnownBeforeTheFirstReadings() async throws {
        for isEarlierSensor in [false, true] {
            try startOver()
            defaults.nightscoutUrl = "https://first.invalid"
            sendSettings()
            for minute in [20.0, 10] { collect(minute) }
            try await watchUploads()
            assertServer([10, 20])
            defaults.nightscoutAPIKey = nil
            if isEarlierSensor {
                let phoneMode = DirectWatchAutoHandoffPhone(directory: directory.appendingPathComponent("phone"), numbers: .init(directory: directory))
                phoneMode.readSensorTime = { [unowned self] in $0 == self.sensor.id ? (self.sensor.startDate, self.now) : nil }
                phone = RootApplicationCoordinator(importingWith: core, activeSensor: nil, nightscout: nightscout, dexcomShare: share,
                                                   postProcessing: BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout,
                                                                                           healthKitManager: nil, readSavedWatchCollectionHandover: { nil }))
                let prefix = "libre2:0102030405060708:"
                let share = DirectWatchPhoneSettings.dexcomShareUploadSettings(defaults)
                let destinations = [DirectWatchUploadDestination.name(DirectWatchPhoneSettings.nightscoutUploadSettings(defaults).destination),
                                    DirectWatchUploadDestination.name(share.baseURL, share.username, share.serialNumber)]
                let earlier = [20.0, 10].map {
                    DirectWatchBgReading(id: prefix + "\(100 - Int($0))", physicalSensorSessionId: prefix + sensor.id, timeStamp: minutesAgo($0), mgDl: 100,
                                         overlapWindow: 30, watchCollectedAt: minutesAgo($0), watchNightscoutOwned: true, watchDexcomShareOwned: true, isAutomatic: true,
                                         uploadDestinations: destinations)
                }
                XCTAssertEqual(phone.importEarlierSensorReadings(earlier, autoHandoff: phoneMode).saved.count, 2)
            } else {
                XCTAssertEqual(importOnPhone(readings.map { watch.forPhone($0) }).count, 2)
            }
            XCTAssertTrue(rows().allSatisfy(\.watchNightscoutOwned))
            StubServer.forget()
            defaults.nightscoutUrl = "https://second.invalid"
            defaults.nightscoutAPIKey = "test"
            try await phoneUploads()
            XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"], "earlier: \(isEarlierSensor)")
            XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 2)
        }
    }

    /// The Watch takes over after seven minutes. Its frame has a recovered reading and the live one. The alerts use the newest visible one.
    func testARecoveredReadingDoesNotHideTheLiveOne() async throws {
        for useFiveMinutes in [true, false] {
            for liveArrivesFirst in [true, false] {
                for (recovered, live) in [(68.0, 74.0), (74, 68)] {
                    try startOver()
                    defaults.useFiveMinuteReadings = useFiveMinutes
                    for minute in 7...12 { ownRow(Double(minute)).isSuppressedByFiveMinuteCadence = useFiveMinutes && minute != 9 }
                    XCTAssertTrue(core.saveChangesSynchronously())
                    func reading(_ minutes: Double, _ mgDl: Double, isHistory: Bool) -> DirectWatchBgReading {
                        .init(id: "test-\(minutes)", physicalSensorSessionId: "session", timeStamp: minutesAgo(minutes), mgDl: mgDl, overlapWindow: 30,
                              watchCollectedAt: minutesAgo(2), watchBackfilled: isHistory, isAutomatic: true)
                    }
                    let frame = [reading(2, live, isHistory: false), reading(4, recovered, isHistory: true)]
                    if liveArrivesFirst { XCTAssertEqual(importOnPhone([frame[0]]).count, 1) }
                    XCTAssertEqual(importOnPhone(frame).count, 2)
                    let newest = rows().filter { !$0.isSuppressedByFiveMinuteCadence }.max { $0.timeStamp < $1.timeStamp }
                    XCTAssertEqual(newest?.timeStamp, minutesAgo(2), "\(useFiveMinutes) \(liveArrivesFirst)")
                    XCTAssertEqual(newest?.finalValue, live)
                    XCTAssertEqual(rows().count, 8)
                    try await settle()
                }
            }
        }
    }

    /// Two live readings arrive late and together. The alerts use the newest visible one, which must be the current one.
    func testAnOlderLiveReadingDoesNotHideTheCurrentOne() async throws {
        for useFiveMinutes in [true, false] {
            for currentArrivesFirst in [true, false] {
                for (older, current) in [(85.0, 55.0), (55, 85)] {
                    try startOver()
                    defaults.useFiveMinuteReadings = useFiveMinutes
                    ownRow(9)
                    XCTAssertTrue(core.saveChangesSynchronously())
                    let batch = [(1.0, current), (4, older)].map { minutes, mgDl in
                        DirectWatchBgReading(id: "test-\(minutes)", physicalSensorSessionId: "session", timeStamp: minutesAgo(minutes), mgDl: mgDl,
                                             overlapWindow: 30, watchCollectedAt: minutesAgo(minutes), isAutomatic: true)
                    }
                    if currentArrivesFirst { XCTAssertEqual(importOnPhone([batch[0]]).count, 1) }
                    XCTAssertEqual(importOnPhone(batch).count, 2)
                    let visible = rows().filter { !$0.isSuppressedByFiveMinuteCadence }.sorted { $0.timeStamp > $1.timeStamp }
                    XCTAssertEqual(minutes(visible.map(\.timeStamp)), useFiveMinutes ? [1, 9] : [1, 4, 9], "\(currentArrivesFirst)")
                    XCTAssertEqual(visible.first?.finalValue, current)
                    try await phoneUploads()
                    guard useFiveMinutes else { continue }
                    let uploaded = StubServer.nightscout.first { $0.key == minutesAgo(1) }?.value.json["sgv"] as? Int
                    XCTAssertEqual(uploaded, Int(current))
                    XCTAssertFalse(minutes(StubServer.nightscout.keys).contains(4))
                }
            }
        }
    }

    /// More readings are waiting than fit in one batch. The recovered ones are older than the live one, and must not arrive before it.
    func testTheLiveReadingIsInTheFirstOfSeveralBatches() async throws {
        for (recovered, live) in [(85.0, 55.0), (55, 85)] {
            try startOver()
            defaults.useFiveMinuteReadings = true
            ownRow(79)
            XCTAssertTrue(core.saveChangesSynchronously())
            func add(_ minutes: Double, _ mgDl: Double, isHistory: Bool, isAutomatic: Bool = true) {
                readings.append(.init(id: "test-\(minutes)", physicalSensorSessionId: "session", timeStamp: minutesAgo(minutes), mgDl: mgDl, overlapWindow: 30,
                                      watchCollectedAt: minutesAgo(isHistory ? 2 : minutes), watchBackfilled: isHistory, isAutomatic: isAutomatic))
            }
            add(2, live, isHistory: false)
            for minute in [4.0, 6, 8] { add(minute, recovered, isHistory: true) }
            for minute in 9...77 { add(Double(minute), 100, isHistory: false) }
            pending = Set(readings.map(\.id))
            var batches: [Int] = []
            while let batch = nextBatch() {
                let ids = try importOnPhone(batch)
                batches.append(ids.count)
                guard !ids.isEmpty else { break }
                confirm(ids)
                let newest = rows().filter { !$0.isSuppressedByFiveMinuteCadence }.max { $0.timeStamp < $1.timeStamp }
                XCTAssertEqual(newest?.timeStamp, minutesAgo(2))
                XCTAssertEqual(newest?.finalValue, live)
            }
            XCTAssertEqual(batches, [72, 1])
            XCTAssertTrue(pending.isEmpty)
            XCTAssertEqual(rows().count, 74)
            // A manual handoff still sends the oldest ones first.
            for index in readings.indices { readings[index].isAutomatic = nil }
            let manual = DirectWatchSingleLinkPolicy.pendingSyncBatch(readings, pendingIDs: Set(readings.map(\.id)), deferredIDs: [], preferredSensorID: nil, now: Date())
            XCTAssertEqual(manual.map(\.id), readings.suffix(72).map(\.id))
            try await settle()
        }
    }

    /// The app can end after any save. Then no reading may stay visible that should be hidden.
    func testNoSaveHasReadingsThatAreHiddenLater() async throws {
        defaults.useFiveMinuteReadings = true
        StubServer.mode = .down
        for minute in stride(from: 20.0, through: 1, by: -1) { collect(minute) }
        var saved: [Int] = []
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: core.mainManagedObjectContext, queue: nil) { [unowned self] _ in
            saved.append(self.rows().filter { !$0.isSuppressedByFiveMinuteCadence }.count)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertEqual(importOnPhone(readings.map { watch.forPhone($0) }).count, 20)
        XCTAssertFalse(saved.isEmpty)
        XCTAssertEqual(Set(saved), [4], "\(saved)")
        try await settle()
    }

    /// The iPhone recovers readings and sends some of them to Dexcom Share. Then a manual handoff delivers the Watch's live copies.
    func testRecoveredReadingsAreSentOnceAndTheOthersAsBefore() async throws {
        defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
        let stored = [30.0, 28, 20].map { ownRow($0, isLive: false) }
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        let sent = minutes(StubServer.share)
        XCTAssertEqual(sent.count, 2)
        for row in stored {
            row.valueIsFromWatch = true
            row.watchReceivedAt = now
        }
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.sharePosts.flatMap { $0 }), [20, 28, 30], "each one once, also the one that was left out")
    }

    /// Nightscout has it from the Watch, and the iPhone's own last upload is older.
    func testAFailedCorrectionIsTriedAgain() async throws {
        collect(10)
        try await watchUploads()
        try await syncAll()
        let row = try XCTUnwrap(rows().first)
        row.watchAdjustedValue = 100
        row.adjustedValue = 150
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.mode = .down
        nightscout.replaceBgReadingsInNightscout(bgReadings: [row])
        try await settle()
        StubServer.mode = .up
        func values() -> [Int] { StubServer.nightscout.values.compactMap { ($0.json["sgv"] as? NSNumber)?.intValue } }
        XCTAssertEqual(values(), [100])
        try await phoneUploads()
        XCTAssertEqual(values(), [150])
        let posts = StubServer.nightscoutPosts.count
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.count, posts)
    }

    /// Dexcom Share refuses a whole request because of one reading that it already has. The new one must still arrive.
    func testANewReadingNextToADuplicateReachesDexcomShare() async throws {
        defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
        collect(20)
        try await watchUploads()
        // The iPhone recovers that minute itself, and has a new one.
        _ = ownRow(20, isLive: false)
        _ = ownRow(10)
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [10, 20])
        XCTAssertEqual(defaults.timeStampLatestDexcomShareUploadedBgReading, minutesAgo(10))
    }

    /// Something between the iPhone and Nightscout answers with success, for example the login page of a hotel.
    func testALoginPageDoesNotCountAsNightscout() async throws {
        defaults.uploadReadingstoDexcomShare = false
        automaticRow(20)
        XCTAssertTrue(core.saveChangesSynchronously())
        for mode in [StubServer.Mode.loginPage, .otherEntries] {
            StubServer.mode = mode
            try await phoneUploads()
        }
        StubServer.mode = .up
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [20])
    }

    func testAReadingThatIsNeverAcceptedHoldsNothingBack() async throws {
        let rows = [50.0, 40, 30, 20, 10].map { automaticRow($0) }
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.neverAccept(rows[1].timeStamp)
        try await phoneUploads()
        assertServer([10, 20, 30, 50])
        XCTAssertFalse(rows[1].watchNightscoutOwned || rows[1].watchDexcomShareOwned)
    }

    /// It keeps its flag at another address, which doesn't have it.
    func testAReadingOfAManualHandoffIsNoNeighbourAtAnotherAddress() throws {
        func chosen(_ destination: String) -> [Double] {
            minutes(accessor.automaticReadingsToUpload(to: .nightscout, destination: destination, since: minutesAgo(60), lastUpload: nil, minutesApart: 4.75).map(\.timeStamp))
        }
        automaticRow(18)
        ownRow(20).watchNightscoutOwned = true
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertEqual(chosen("first"), [])
        XCTAssertEqual(chosen("second"), [18])
    }

    /// The saved record of the service is lost, for example because the readings come from a backup.
    func testFlagsOfAnUnknownDestinationDoNotCount() async throws {
        let row = automaticRow(20)
        (row.watchNightscoutOwned, row.watchDexcomShareOwned) = (true, true)
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        assertServer([20])
    }

    func testARestoredAutomaticReadingIsNotMarkedAsSent() async throws {
        let row = automaticRow(20)
        (row.watchNightscoutOwned, row.watchDexcomShareOwned) = (true, true)
        automaticRow(18).isSuppressedByFiveMinuteCadence = true
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        let (recovered, manual) = (ownRow(30, isLive: false), ownRow(40))
        BgReadingsAccessor.markAsSent(recovered, nightscout: true, dexcomShare: false, isAutomatic: true)
        manual.watchNightscoutOwned = true
        XCTAssertTrue(core.saveChangesSynchronously())
        let service = BackupService(coreDataManager: core)
        let archive = try await service.createBackup(options: BackupOptions(
            includesSettings: false, includesAccounts: false, includesBgReadings: true, includesTreatments: false, passphrase: "test"))
        defer { try? FileManager.default.removeItem(at: archive.url.deletingLastPathComponent()) }
        let inspection = try service.inspectBackup(at: archive.url, passphrase: "test")
        let other = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        // The normal storage of Apple Health skips it. A second restore doesn't offer it again.
        let health = HealthKitManager(coreDataManager: other, healthStore: TestHealthStore(), isInitialized: false)
        for (mode, expected) in [(BackupMergeMode.fillGaps, [row.id]), (.replaceRange, []), (.fillGaps, [])] {
            defaults.removeObject(forKey: "pendingHealthKitReplacements")
            _ = try await BackupService(coreDataManager: other).restore(inspection: inspection, mode: mode, restoresSettings: false,
                                                                        restoredAccountCategories: [])
            XCTAssertEqual((defaults.dictionary(forKey: "pendingHealthKitReplacements") ?? [:]).keys.sorted(), expected, mode.rawValue)
        }
        withExtendedLifetime(health) {}
        let restored = try XCTUnwrap(other.mainManagedObjectContext.fetch(BgReading.fetchRequest()).first { $0.id == row.id })
        XCTAssertTrue(restored.isAutomaticWatchReading)
        XCTAssertFalse(restored.watchNightscoutOwned || restored.watchDexcomShareOwned)
        let owned = try other.mainManagedObjectContext.fetch(BgReading.fetchRequest()).filter(\.watchNightscoutOwned).map(\.id)
        XCTAssertEqual(owned, [manual.id], "only the one of a manual handoff")
    }

    /// The app of the Watch can be started before the first unlock after a restart. Each queue recovers without the other one.
    func testTheWatchUploadsOnceItsQueuesCanBeRead() async throws {
        let names = ["DirectWatchNightscoutOutbox.json", "DirectWatchDexcomShareOutbox.json"]
        for unreadable in [names, [names[0]], [names[1]]] {
            try startOver()
            // The app ended before the uploaders heard that this one was saved.
            let reading = DirectWatchBgReading(id: "test-20", physicalSensorSessionId: "session", timeStamp: minutesAgo(20), mgDl: 100, overlapWindow: 30,
                                               watchCollectedAt: minutesAgo(20), isAutomatic: true)
            _ = watch.stageAutomaticReading(reading, alongside: [], phoneReachable: false, services: [.nightscout, .dexcomShare], spacing: spacing)
            (readings, pending) = ([reading], [reading.id])
            let revision = defaults.double(forKey: DirectWatchSettings.revisionKey)
            let urls = unreadable.map(watchDirectory.appendingPathComponent)
            for url in urls { try setReadable(false, url) }
            watch = DirectWatchUploadCoordinator(nightscoutUploader: .init(directory: watchDirectory, send: StubServer.fromWatch),
                                                 dexcomShareUploader: .init(directory: watchDirectory, send: StubServer.fromWatch))
            watch.compareQueues(with: readings, pendingIDs: pending)
            watch.restoreSingleLinkUploads(revision: revision)
            XCTAssertEqual(watch.cloudUploadEnabled, unreadable.count == 1)
            for url in urls { try setReadable(true, url) }
            watch.readQueuesAgain(in: readings, pendingIDs: pending)
            watch.restoreSingleLinkUploads(revision: revision)
            collect(10)
            try await settle()
            assertServer([10, 20])
        }
    }

    func testAnotherShareRegionCountsAlsoWhileUploadsAreOff() async throws {
        collect(10)
        try await watchUploads()
        let sent = try XCTUnwrap(readings.first)
        defaults.uploadReadingstoDexcomShare = false
        sendSettings()
        XCTAssertEqual(watch.forPhone(sent).watchDexcomShareOwned, true, "the same region still has it")
        defaults.useUSDexcomShareurl.toggle()
        sendSettings()
        XCTAssertEqual(watch.forPhone(sent).watchDexcomShareOwned, false)
        XCTAssertEqual(watch.forPhone(sent).watchNightscoutOwned, true)
    }

    /// Three refused readings end an upload. The next one goes on behind them.
    func testReadingsThatAreNeverAcceptedDoNotStopEachUploadAtTheSamePlace() async throws {
        DirectWatchRefusedReadings.retryDelay = 0
        defer { DirectWatchRefusedReadings.retryDelay = 60 * 60 }
        let rows = [60.0, 50, 40, 30, 20].map { automaticRow($0) }
        // Only this one is too close to a refused one.
        automaticRow(39)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.neverAccept(rows[0].timeStamp, rows[1].timeStamp, rows[2].timeStamp)
        try await phoneUploads()
        assertServer([])
        try await phoneUploads()
        assertServer([20, 30, 39])
        // The first upload that found nothing else has forgotten them.
        StubServer.neverAccept()
        try await phoneUploads()
        assertServer([20, 30, 39, 50, 60])
    }

    func testARefusedReadingIsLeftAloneForAnHour() async throws {
        let refused = automaticRow(20)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.neverAccept(refused.timeStamp)
        try await phoneUploads()
        XCTAssertNotNil(share.state.uploadError)
        ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        assertServer([5])
        XCTAssertNil(share.state.uploadError)
        let requests = StubServer.requests
        try await phoneUploads()
        XCTAssertEqual(StubServer.requests, requests)
        XCTAssertNil(share.state.uploadError)
    }

    func testARefusedReadingOfTheIPhoneDoesNotHoldBackTheOthersInDexcomShare() async throws {
        automaticRow(20)
        let own = ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.neverAccept(own.timeStamp)
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [20])
        XCTAssertNil(defaults.timeStampLatestDexcomShareUploadedBgReading)
        XCTAssertNotNil(share.state.uploadError)
        StubServer.neverAccept()
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [5, 20])
    }

    /// Dexcom Share has one reading of the request already, so the others are sent one by one. It never accepts one of them.
    func testARefusedReadingNextToAKnownOneDoesNotHoldBackTheOthers() async throws {
        defaults.nightscoutEnabled = false
        let known = ownRow(30)
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [30])
        // The app ended before it saved how far it was.
        defaults.timeStampLatestDexcomShareUploadedBgReading = known.timeStamp.addingTimeInterval(-60)
        ownRow(20)
        let refused = ownRow(10)
        let newest = ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.neverAccept(refused.timeStamp)
        StubServer.reportsKnownFirst()
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [5, 20, 30])
        XCTAssertEqual(defaults.timeStampLatestDexcomShareUploadedBgReading, known.timeStamp.addingTimeInterval(-60), "it gets a second chance")
        try await phoneUploads()
        XCTAssertEqual(defaults.timeStampLatestDexcomShareUploadedBgReading, newest.timeStamp)
    }

    /// The iPhone recovered a reading, the Watch sent its copy, and the iPhone's upload went on. Then the account changes.
    func testARecoveredReadingAlsoGetsToTheNewShareAccount() async throws {
        let account = defaults.dexcomShareAccountName
        for hasEnded in [false, true] {
            try startOver()
            defaults.dexcomShareAccountName = account
            defaults.timeStampLatestDexcomShareUploadedBgReading = nil
            defaults.nightscoutEnabled = false
            ownRow(20, isLive: false)
            XCTAssertTrue(core.saveChangesSynchronously())
            XCTAssertTrue(share.checkAutomaticDestination())
            sendSettings()
            collect(20)
            try await watchUploads()
            XCTAssertEqual(minutes(StubServer.share), [20])
            if hasEnded {
                // The import for a sensor that was stopped.
                _ = try RootApplicationCoordinator.insertEarlierWatchReadings(readings.map(watch.forPhone), sensorID: sensor.id, deviceName: "test",
                                                                              receivedAt: Date(), context: core.mainManagedObjectContext)
            } else {
                try await syncAll()
            }
            ownRow(5)
            XCTAssertTrue(core.saveChangesSynchronously())
            try await phoneUploads()
            XCTAssertEqual(minutes(StubServer.share), [5, 20])
            StubServer.reset()
            defaults.dexcomShareAccountName = "second"
            try await phoneUploads()
            XCTAssertEqual(minutes(StubServer.share), [20], "ended: \(hasEnded)")
        }
    }

    /// Its time can be some seconds apart from the Watch's copy, which Nightscout has.
    func testSmoothingAddsNoSecondEntryForAReadingTheWatchSent() async throws {
        defaults.uploadReadingstoDexcomShare = false
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        let (recovered, own) = (ownRow(20, isLive: false), ownRow(10))
        XCTAssertTrue(core.saveChangesSynchronously())
        BgReadingsAccessor.markAsSent(recovered, nightscout: true, dexcomShare: false, isAutomatic: true)
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(5)
        nightscout.replaceBgReadingsInNightscout(bgReadings: [recovered, own])
        try await settle()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [10])
    }

    /// The Watch reports its copy while the correction waits.
    func testAWaitingCorrectionOfAReadingTheWatchSentIsDropped() async throws {
        defaults.uploadReadingstoDexcomShare = false
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        let recovered = ownRow(20, isLive: false)
        let own = ownRow(10)
        XCTAssertTrue(core.saveChangesSynchronously())
        nightscout.replaceBgReadingsInNightscout(bgReadings: [recovered, own])
        try await settle()
        XCTAssertEqual(StubServer.nightscout.count, 0, "nothing is uploaded yet, so they wait")
        BgReadingsAccessor.markAsSent(recovered, nightscout: true, dexcomShare: false, isAutomatic: true)
        XCTAssertTrue(core.saveChangesSynchronously())
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(5)
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [10])
    }

    func testAReadingOfAManualHandoffStaysWithTheWatchAfterAnAddressChange() async throws {
        defaults.uploadReadingstoDexcomShare = false
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        let manual = ownRow(20)
        BgReadingsAccessor.markAsSent(manual, nightscout: true, dexcomShare: false, isAutomatic: false)
        ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        defaults.nightscoutUrl = "https://second.invalid"
        try await phoneUploads()
        XCTAssertTrue(manual.watchNightscoutOwned)
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [5])
    }

    /// Dexcom Share has one reading of the request already. While the others are sent one by one, there is an outage.
    func testAnOutageWhileReadingsAreSentOneByOneRepeatsNone() async throws {
        for mode in [StubServer.Mode.outage, .tooManyRequests] {
            try startOver()
            defaults.nightscoutEnabled = false
            defaults.timeStampLatestDexcomShareUploadedBgReading = nil
            let known = ownRow(30)
            XCTAssertTrue(core.saveChangesSynchronously())
            try await phoneUploads()
            let cursor = known.timeStamp.addingTimeInterval(-60)
            defaults.timeStampLatestDexcomShareUploadedBgReading = cursor
            for minute in [20.0, 10, 5] { ownRow(minute) }
            XCTAssertTrue(core.saveChangesSynchronously())
            StubServer.reportsKnownFirst()
            StubServer.duringNextPost { StubServer.duringNextPost { StubServer.duringNextPost { StubServer.mode = mode } } }
            try await phoneUploads()
            XCTAssertTrue((2 ... 3).contains(StubServer.share.count), "it stopped in the middle")
            // However often it happens, no reading counts as refused.
            for _ in 0..<3 { try await phoneUploads() }
            XCTAssertEqual(defaults.timeStampLatestDexcomShareUploadedBgReading, cursor)
            StubServer.mode = .up
            try await phoneUploads()
            XCTAssertEqual(minutes(StubServer.share), [5, 10, 20, 30])
            let posts = StubServer.sharePosts.flatMap { $0 }
            XCTAssertEqual(posts.count, Set(posts).count)
        }
    }

    /// It failed often before. Once the network is back, it must not wait for an hour.
    func testWithoutANetworkAReadingWaitsAtMostFifteenMinutes() async throws {
        defaults.nightscoutEnabled = false
        sendSettings()
        StubServer.mode = .down
        collect(10)
        try await settle()
        let url = watchDirectory.appendingPathComponent("DirectWatchDexcomShareOutbox.json")
        func change(_ action: (inout [String: Any]) -> Void) throws {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var deliveries = try XCTUnwrap(json["deliveries"] as? [String: [String: Any]])
            for id in deliveries.keys { action(&deliveries[id]!) }
            json["deliveries"] = deliveries
            try JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        try change { $0["failures"] = 10; $0["retryAt"] = nil }
        startWatch()
        let requests = StubServer.requests
        try await watchUploads()
        XCTAssertGreaterThan(StubServer.requests, requests)
        var delays: [TimeInterval] = []
        try change { delays.append(Date(timeIntervalSinceReferenceDate: $0["retryAt"] as? Double ?? .infinity).timeIntervalSinceNow) }
        XCTAssertEqual(delays.count, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(delays.first), 15 * 60)
        XCTAssertGreaterThan(try XCTUnwrap(delays.first), 10 * 60)
    }

    /// The queue couldn't be read at launch, and then there is none.
    func testTheWatchUploadsWhenThereIsNoQueueAfterAReadError() async throws {
        try startOver()
        let urls = ["DirectWatchNightscoutOutbox.json", "DirectWatchDexcomShareOutbox.json"].map(watchDirectory.appendingPathComponent)
        for url in urls {
            try Data("{}".utf8).write(to: url)
            try setReadable(false, url)
        }
        startWatch()
        for url in urls {
            try setReadable(true, url)
            try FileManager.default.removeItem(at: url)
        }
        watch.readQueuesAgain(in: [], pendingIDs: [])
        sendSettings()
        collect(10)
        try await watchUploads()
        assertServer([10])
    }

    func testAPassingRefusalNextToAKnownReadingLosesNothing() async throws {
        defaults.nightscoutEnabled = false
        let known = ownRow(30)
        XCTAssertTrue(core.saveChangesSynchronously())
        try await phoneUploads()
        defaults.timeStampLatestDexcomShareUploadedBgReading = known.timeStamp.addingTimeInterval(-60)
        let refused = ownRow(10)
        ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.neverAccept(refused.timeStamp)
        StubServer.reportsKnownFirst()
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [5, 30])
        StubServer.neverAccept()
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.share), [5, 10, 30])
        XCTAssertNil(share.state.uploadError)
    }

    /// The first address still has the entry of the Watch, with the id of the Watch.
    func testBackAtTheFirstAddressTheReadingsOfTheWatchAreNoConflict() async throws {
        defaults.uploadReadingstoDexcomShare = false
        sendSettings()
        collect(20)
        try await watchUploads()
        XCTAssertNotNil(StubServer.nightscout.values.first?.id)
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        let row = ownRow(20, isLive: false)
        row.timeStamp = try XCTUnwrap(StubServer.nightscout.keys.first)
        BgReadingsAccessor.markAsSent(row, nightscout: true, dexcomShare: false, isAutomatic: true)
        ownRow(5)
        XCTAssertTrue(core.saveChangesSynchronously())
        let first = defaults.nightscoutUrl
        defaults.nightscoutUrl = "https://second.invalid"
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        defaults.nightscoutUrl = first
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [5, 20])
        XCTAssertNotNil(defaults.timeStampLatestNightscoutUploadedBgReading)
    }

    /// The readings are hidden during their upload, and the address changes while they are being removed from the old one.
    func testNothingIsDeletedAtANewAddress() async throws {
        defaults.uploadReadingstoDexcomShare = false
        let rows = (1...60).map { automaticRow(Double($0) * 5) }
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.duringNextPost { rows.forEach { $0.isSuppressedByFiveMinuteCadence = true } }
        StubServer.duringNextDelete { self.defaults.nightscoutUrl = "https://second.invalid" }
        try await phoneUploads()
        XCTAssertEqual(StubServer.deleteHosts, ["first.invalid"], "one of two requests")
    }

    /// The same message arrives twice, and the second one only after both devices have changed to another address.
    func testALateMessageAboutTheOldAddressDoesNotCountForTheNewOne() async throws {
        collect(20)
        try await watchUploads()
        let batch = try XCTUnwrap(nextBatch())
        confirm(try importOnPhone(batch))
        StubServer.mode = .down
        defaults.nightscoutUrl = "https://second.invalid"
        defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
        try await settle()
        StubServer.reset()
        sendSettings()
        StubServer.mode = .down
        try await phoneUploads()
        XCTAssertEqual(try importOnPhone(batch).count, 1)
        try await settle()
        StubServer.mode = .up
        try await phoneUploads()
        assertServer([20])
    }

    /// The Watch reported "sent" for the old address. The message arrives after the change, as the first or the second one about the reading.
    func testSentToTheOldAddressDoesNotCountForTheNewOne() async throws {
        for hasNewerMessage in [false, true] {
            try startOver()
            defaults.nightscoutUrl = "https://first.invalid"
            defaults.dexcomShareAccountName = "first-\(UUID().uuidString)"
            try await settle()
            sendSettings()
            // The iPhone knows the address before the change.
            collect(40)
            try await syncAll()
            collect(20)
            try await watchUploads()
            let old = try XCTUnwrap(nextBatch())
            XCTAssertEqual(try JSONDecoder().decode([DirectWatchBgReading].self, from: old).map(\.watchNightscoutOwned), [true])
            StubServer.mode = .down
            defaults.nightscoutUrl = "https://second.invalid"
            defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
            try await settle()
            StubServer.reset()
            StubServer.mode = .down
            try await phoneUploads()
            if hasNewerMessage {
                sendSettings()
                let newer = try JSONDecoder().decode([DirectWatchBgReading].self, from: old).map { reading in
                    var reading = reading
                    (reading.watchNightscoutOwned, reading.watchDexcomShareOwned) = (false, false)
                    return reading
                }
                XCTAssertEqual(importOnPhone(newer).count, 1)
            }
            XCTAssertEqual(try importOnPhone(old).count, 1)
            try await settle()
            StubServer.mode = .up
            try await phoneUploads()
            assertServer([20, 40])
        }
    }

    /// The Watch doesn't know the new address yet when it collects and sends the reading. They are the first ones the iPhone gets, or later ones.
    func testTheWatchStillSendsToTheOldAddressAfterTheChange() async throws {
        for isFirst in [true, false] {
            try startOver()
            defaults.nightscoutUrl = "https://first.invalid"
            defaults.dexcomShareAccountName = "first-\(UUID().uuidString)"
            try await settle()
            sendSettings()
            if !isFirst {
                collect(40)
                try await syncAll()
            }
            // The change is older than the readings.
            defaults.nightscoutUrl = "https://second.invalid"
            defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
            try await phoneUploads()
            for service in [DirectWatchUploadService.nightscout, .dexcomShare] {
                let key = BgReadingsAccessor.stateKey(of: service)
                guard let data = defaults.data(forKey: key) else { continue }
                var state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                state["changedAt"] = minutesAgo(30).timeIntervalSinceReferenceDate
                defaults.set(try JSONSerialization.data(withJSONObject: state), forKey: key)
            }
            collect(20)
            try await watchUploads()
            let batch = try XCTUnwrap(nextBatch())
            XCTAssertEqual(try JSONDecoder().decode([DirectWatchBgReading].self, from: batch).map(\.watchNightscoutOwned), [true])
            StubServer.reset()
            confirm(try importOnPhone(batch))
            try await phoneUploads()
            assertServer([20])
            XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
        }
    }

    /// The history is rebuilt with five-minute readings. The Watch says only then that it sent one that was removed.
    func testALateSentDoesNotKeepOutTheReplacement() async throws {
        for minute in [10.0, 12] { automaticRow(minute) }
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        let stored = rows().sorted { $0.timeStamp > $1.timeStamp }
        stored[0].isSuppressedByFiveMinuteCadence = true
        XCTAssertTrue(core.saveChangesSynchronously())
        BgReadingsAccessor.markAsSent(stored[0], nightscout: true, dexcomShare: false, isAutomatic: true)
        defaults.uploadReadingstoDexcomShare = false
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [12])
    }

    /// The older reading still waits when the newer one is already sent.
    func testAWaitingReadingNextToASentOneAfterAChangedUploadInterval() async throws {
        defaults.storeFrequentReadingsInNightscout = true
        sendSettings()
        StubServer.mode = .down
        collect(12)
        try await settle()
        StubServer.mode = .up
        collect(11)
        try await settle()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [11])
        defaults.storeFrequentReadingsInNightscout = false
        defaults.nightscoutAPIKey = "changed"
        sendSettings()
        try await watchUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [11])
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 0)
    }

    /// The address or the password changes while the Watch waits for an answer, which is then lost.
    func testTheWatchDoesNotAskWithTheOldSettingsAfterAChange() async throws {
        for changesAddress in [true, false] {
            try startOver()
            defaults.uploadReadingstoDexcomShare = false
            sendSettings()
            StubServer.holdsWatch = true
            collect(10)
            for _ in 0..<40 where StubServer.held < 1 { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(StubServer.held, 1)
            StubServer.mode = .answerLost
            if changesAddress { defaults.nightscoutUrl = "https://second.invalid" } else { defaults.nightscoutAPIKey = "changed" }
            sendSettings()
            StubServer.holdsWatch = false
            try await settle()
            XCTAssertEqual(StubServer.nightscoutPosts.count, 1)
            XCTAssertEqual(StubServer.requests, 1, "it asked whether the reading had arrived")
            defaults.nightscoutUrl = "https://first.invalid"
        }
        // Only the general message is there, so the uploader still has the old settings.
        try startOver()
        StubServer.holdsWatch = true
        collect(10)
        for _ in 0..<40 where StubServer.held < 1 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(StubServer.held, 1)
        StubServer.mode = .answerLost
        watch.nightscoutUploader.collectionAllowsUpload = { false }
        StubServer.holdsWatch = false
        try await settle()
        XCTAssertEqual(StubServer.requests, 1, "it asked whether the reading had arrived")
    }

    /// The Watch is alone for a while, or the services are down. Each waiting reading would fail on its own.
    func testWithoutANetworkOrServiceTheWatchTriesOnlyOnce() async throws {
        let waiting = (1...20).map { Double($0) * 5 + 5 }
        for mode in [StubServer.Mode.down, .outage] {
            try startOver()
            defaults.nightscoutUseSchedule = true
            defaults.nightscoutSchedule = "0"
            defaults.dexcomShareUploadUseSchedule = true
            defaults.dexcomShareUploadSchedule = "0"
            sendSettings()
            for minute in waiting.reversed() { collect(minute) }
            XCTAssertEqual(StubServer.requests, 0)
            StubServer.mode = mode
            defaults.nightscoutUseSchedule = false
            defaults.dexcomShareUploadUseSchedule = false
            sendSettings()
            try await watchUploads()
            // Nightscout is also asked whether the reading arrived. During an outage, the login of Dexcom Share works.
            XCTAssertLessThanOrEqual(StubServer.requestsOfWatch, mode == .down ? 3 : 5)
            StubServer.mode = .up
            collect(5)
            try await watchUploads()
            // The two that failed keep their own delay.
            XCTAssertGreaterThanOrEqual(StubServer.nightscout.count, 20)
            XCTAssertGreaterThanOrEqual(StubServer.share.count, 20)
            try await syncAll()
            assertServer([5] + waiting)
        }
    }

    func testAnAnswerAboutOneRequestIsNoOutage() {
        func isOutage(_ status: Int, _ body: String = "") -> Bool {
            DirectWatchUploadPause.isOutage((Data(body.utf8), HTTPURLResponse(url: directory, statusCode: status, httpVersion: nil, headerFields: nil)!))
        }
        XCTAssertTrue([429, 500, 503].allSatisfy { isOutage($0) })
        XCTAssertTrue(isOutage(500, "[]"))
        XCTAssertFalse([200, 400, 401].contains { isOutage($0) })
        XCTAssertTrue([429, 503].allSatisfy { isOutage($0, #"{"Code":"TooManyRequests"}"#) })
        XCTAssertFalse(isOutage(500, #"{"Code":"DuplicateEgvPosted"}"#))
    }

    /// The app of the Watch ended after the first service had saved the new settings.
    func testAServiceWithOlderSettingsSendsNothingAfterALaunch() throws {
        let old = defaults.double(forKey: DirectWatchSettings.revisionKey)
        defaults.dexcomShareAccountName = "second"
        DirectWatchSettings.advanceRevision()
        let settings = DirectWatchSingleLinkPhoneCoordinator.makeAutomaticSettings(
            alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), watchCollectionAdjustment: nil)
        var payload: [String: Any] = [:]
        payload[DirectWatchUploadSettings.nightscoutConfigurationKey] = try JSONEncoder().encode(settings.nightscout)
        payload[DirectWatchUploadSettings.nightscoutCredentialsKey] = try JSONEncoder().encode(XCTUnwrap(settings.credentials))
        XCTAssertTrue(watch.nightscoutUploader.receiveConfiguration(payload, requirePersistence: true))
        watch = DirectWatchUploadCoordinator(nightscoutUploader: .init(directory: watchDirectory, send: StubServer.fromWatch),
                                             dexcomShareUploader: .init(directory: watchDirectory, send: StubServer.fromWatch))
        XCTAssertEqual(watch.settingsRevisions, [settings.nightscout.revision, old])
        XCTAssertEqual(watch.singleLinkReadyServices(revision: settings.nightscout.revision), [.nightscout])
    }

    /// Then the normal upload would pass a reading that only the old destination has.
    func testTheIPhoneWaitsWhenItCannotCheckAChangedDestination() async throws {
        let rows = [ownRow(20, isLive: false), ownRow(10)]
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertTrue(nightscout.checkAutomaticDestination() && share.checkAutomaticDestination())
        BgReadingsAccessor.markAsSent(rows[0], nightscout: true, dexcomShare: true, isAutomatic: true)
        XCTAssertTrue(core.saveChangesSynchronously())
        // Without its values it can't be saved, and nothing else can.
        let broken = NSEntityDescription.insertNewObject(forEntityName: "Calibration", into: core.mainManagedObjectContext)
        defaults.nightscoutUrl = "https://second.invalid"
        defaults.dexcomShareAccountName = "second"
        try await phoneUploads()
        assertServer([])
        core.mainManagedObjectContext.delete(broken)
        try await phoneUploads()
        assertServer([10, 20])
    }

    func testTheWatchSendsOnlyTheLastEightHoursToDexcomShare() async throws {
        for minute in [600.0, 20] { collect(minute) }
        try await watchUploads()
        assertServer([20, 600], shareExpected: [20])
        XCTAssertEqual(pending.count, 2)
    }

    /// The clock was set back after the uploads were turned on.
    func testUploadsThatWereTurnedOnInTheFuture() async throws {
        for key in Self.otherKeys where key.hasSuffix("EnabledSince") { defaults.set(Date(timeIntervalSinceNow: 3600), forKey: key) }
        sendSettings()
        collect(10)
        try await watchUploads()
        assertServer([10])
    }

    /// The iPhone recovered the reading itself, and heard that the Watch had sent it. Then the address changes.
    func testARecoveredReadingOfTheIPhoneAlsoGetsToTheNewAddress() async throws {
        defaults.uploadReadingstoDexcomShare = false
        let row = ownRow(20, isLive: false)
        XCTAssertTrue(core.saveChangesSynchronously())
        XCTAssertTrue(nightscout.checkAutomaticDestination())
        BgReadingsAccessor.markAsSent(row, nightscout: true, dexcomShare: false, isAutomatic: true)
        XCTAssertTrue(row.watchNightscoutOwned)
        defaults.nightscoutUrl = "https://second.invalid"
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [20])
        XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
    }

    /// The user removes the password during the first of several requests.
    func testTheIPhoneStopsWhenThePasswordIsRemoved() async throws {
        defaults.uploadReadingstoDexcomShare = false
        for minute in 1...(ConstantsNightscout.maxReadingsToUpload + 20) { automaticRow(Double(minute) * 5) }
        XCTAssertTrue(core.saveChangesSynchronously())
        StubServer.duringNextPost { self.defaults.nightscoutAPIKey = nil }
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.count, 1)
    }

    /// The history is rebuilt before the iPhone uploads anything to the new address.
    func testNothingIsDeletedAtAnAddressThatHasNothingYet() async throws {
        remember("https://first.invalid")
        for minute in [10.0, 20] { collect(minute) }
        try await syncAll()
        XCTAssertTrue(rows().allSatisfy(\.watchNightscoutOwned))
        StubServer.forget()
        defaults.nightscoutUseSchedule = true
        defaults.nightscoutSchedule = "0"
        defaults.nightscoutUrl = "https://second.invalid"
        try await settle()
        nightscout.replaceBgReadingsInNightscout(bgReadings: [], bgReadingsToDelete: rows())
        try await settle()
        XCTAssertEqual(StubServer.deleteHosts, [])
        XCTAssertFalse(rows().contains(where: \.watchNightscoutOwned))
    }

    /// Many readings wait on the Watch when it hears that it should upload fewer.
    func testAShorterQueueAfterAChangedUploadInterval() async throws {
        defaults.storeFrequentReadingsInNightscout = true
        sendSettings()
        StubServer.mode = .down
        for minute in stride(from: 20.0, through: 1, by: -1) { collect(minute) }
        try await settle()
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 20)
        defaults.storeFrequentReadingsInNightscout = false
        // It also makes the Watch try again.
        defaults.nightscoutAPIKey = "changed"
        StubServer.mode = .up
        sendSettings()
        try await watchUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [5, 10, 15, 20])
        XCTAssertEqual(pending.count, 20, "the iPhone still gets all of them")
        try await syncAll()
        try await phoneUploads()
        assertServer([5, 10, 15, 20])
    }

    /// Otherwise the Watch would never upload again, and ask the iPhone for its settings without an end.
    func testADamagedUploadQueueStartsAgain() async throws {
        let names = ["DirectWatchNightscoutOutbox.json", "DirectWatchDexcomShareOutbox.json"]
        StubServer.mode = .down
        collect(20)
        try await settle()
        for name in names { try Data("broken".utf8).write(to: watchDirectory.appendingPathComponent(name)) }
        StubServer.mode = .up
        XCTAssertFalse(watch.hasNoSettings)
        let restarted = DirectWatchUploadCoordinator(nightscoutUploader: .init(directory: watchDirectory, send: StubServer.fromWatch),
                                                     dexcomShareUploader: .init(directory: watchDirectory, send: StubServer.fromWatch))
        XCTAssertTrue(restarted.hasNoSettings, "the Watch asks the iPhone for them")
        XCTAssertEqual(restarted.settingsRevisions, [nil, nil])
        startWatch()
        XCTAssertFalse(watch.hasNoSettings)
        XCTAssertEqual(watch.settingsRevisions, Array(repeating: defaults.double(forKey: DirectWatchSettings.revisionKey), count: 2))
        XCTAssertTrue(watch.nightscoutUploader.isReady && watch.dexcomShareUploader.isReady)
        for name in names {
            XCTAssertEqual(try Data(contentsOf: watchDirectory.appendingPathComponent(name + ".damaged")), Data("broken".utf8))
        }
        collect(10)
        try await watchUploads()
        assertServer([10])
        try await syncAll()
        try await phoneUploads()
        assertServer([10, 20])
    }

    /// The Watch sends a reading again that is saved already, and the iPhone can't look it up just then.
    func testAFailedLookupDoesNotStoreAReadingTwice() async throws {
        final class FailingAccessor: BgReadingsAccessor {
            override func bgReadings(from: Date?, to: Date?, on managedObjectContext: NSManagedObjectContext, includingSuppressed: Bool,
                                     includingEndpoints: Bool) throws -> [BgReading] { throw CocoaError(.fileReadUnknown) }
        }
        collect(20)
        let batch = try XCTUnwrap(nextBatch())
        XCTAssertEqual(try importOnPhone(batch).count, 1)
        let working = accessor
        accessor = FailingAccessor(coreDataManager: core)
        XCTAssertEqual(try importOnPhone(batch), [])
        accessor = working
        XCTAssertEqual(rows().count, 1)
        XCTAssertEqual(try importOnPhone(batch).count, 1)
        XCTAssertEqual(rows().count, 1)
        try await settle()
    }

    /// An outage or an account problem says nothing about the reading.
    func testAnOutageIsNotARefusedReading() async throws {
        for (mode, hasOwn) in [(StubServer.Mode.outage, false), (.outage, true), (.tooManyRequests, false), (.tooManyRequests, true), (.noReceiver, false), (.noReceiver, true)] {
            try startOver()
            defaults.nightscoutEnabled = false
            defaults.timeStampLatestDexcomShareUploadedBgReading = nil
            for minute in [40.0, 30, 20] { automaticRow(minute) }
            if hasOwn { ownRow(5) }
            XCTAssertTrue(core.saveChangesSynchronously())
            StubServer.mode = mode
            share.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
            try await settle()
            XCTAssertEqual(StubServer.failedUploads, 1, "\(mode) \(hasOwn)")
            StubServer.mode = .up
            share.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
            try await settle()
            XCTAssertEqual(minutes(StubServer.share), hasOwn ? [5, 20, 30, 40] : [20, 30, 40])
        }
    }
}

/// Never touches Apple Health, and never answers.
private final class TestHealthStore: HKHealthStore {
    private(set) var queries = 0
    override func authorizationStatus(for type: HKObjectType) -> HKAuthorizationStatus { .notDetermined }
    override func execute(_ query: HKQuery) { queries += 1 }
    override func save(_ object: HKObject, withCompletion completion: @escaping (Bool, Error?) -> Void) {}
    override func delete(_ objects: [HKObject], withCompletion completion: @escaping (Bool, Error?) -> Void) {}
}

/// One server for both devices. It keeps one Nightscout entry per time and type, and refuses another `_id` for it. Dexcom
/// Share refuses a whole request when it has one of its readings. That is the worst case, the real answer is not known.
private final class StubServer: URLProtocol {
    enum Mode { case up, down, answerLost, loginPage, otherEntries, outage, tooManyRequests, noReceiver }
    typealias Entry = (date: Date, hasID: Bool)

    private struct State {
        var mode = Mode.up
        var requests = 0
        var requestsOfWatch = 0
        var nightscout: [Date: (id: String?, json: [String: Any])] = [:]
        var nightscoutPosts: [[Entry]] = []
        var hosts: Set<String> = []
        var deleteHosts: [String] = []
        var failedUploads = 0
        var duringNextDelete: (() -> Void)?
        var share: Set<Date> = []
        var shareValues: [Int] = []
        var sharePosts: [[Date]] = []
        var holdsWatch = false
        var holdsWatchReads = false
        var held = 0
        var failsAfterPosts: Int?
        var duringNextPost: (() -> Void)?
        var isShareSessionExpired = false
        var neverAccepted: Set<Date> = []
        var reportsKnownFirst = false
    }
    private static let lock = NSLock()
    private static var state = State()

    static func reset() { lock.withLock { state = State() } }
    /// Runs on the main thread after the server has the next readings of the iPhone, and before the iPhone gets the answer.
    static func duringNextPost(_ action: @escaping () -> Void) { lock.withLock { state.duringNextPost = action } }
    static func duringNextDelete(_ action: @escaping () -> Void) { lock.withLock { state.duringNextDelete = action } }
    static var failedUploads: Int { lock.withLock { state.failedUploads } }
    static var deleteHosts: [String] { lock.withLock { state.deleteHosts } }
    static func neverAccept(_ dates: Date...) { lock.withLock { state.neverAccepted = Set(dates) } }
    /// Of two reasons to refuse a request, it names the known reading.
    static func reportsKnownFirst() { lock.withLock { state.reportsKnownFirst = true } }
    static func expireShareSession() { lock.withLock { state.isShareSessionExpired = true } }
    static func forget() { lock.withLock { (state.nightscoutPosts, state.hosts) = ([], []) } }
    static var mode: Mode { get { lock.withLock { state.mode } } set { lock.withLock { state.mode = newValue } } }
    static var holdsWatch: Bool { get { lock.withLock { state.holdsWatch } } set { lock.withLock { state.holdsWatch = newValue } } }
    static var holdsWatchReads: Bool { get { lock.withLock { state.holdsWatchReads } } set { lock.withLock { state.holdsWatchReads = newValue } } }
    static var failsAfterPosts: Int? { get { lock.withLock { state.failsAfterPosts } } set { lock.withLock { state.failsAfterPosts = newValue } } }
    static var held: Int { lock.withLock { state.held } }
    static var requests: Int { lock.withLock { state.requests } }
    static var requestsOfWatch: Int { lock.withLock { state.requestsOfWatch } }
    static var nightscout: [Date: (id: String?, json: [String: Any])] { lock.withLock { state.nightscout } }
    static var nightscoutPosts: [[Entry]] { lock.withLock { state.nightscoutPosts } }
    static var nightscoutHosts: Set<String> { lock.withLock { state.hosts } }
    static var share: Set<Date> { lock.withLock { state.share } }
    static var shareValues: [Int] { lock.withLock { state.shareValues } }
    static var sharePosts: [[Date]] { lock.withLock { state.sharePosts } }

    @MainActor static func fromWatch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { state.requestsOfWatch += 1 }
        if request.httpMethod == "POST", holdsWatch {
            lock.withLock { state.held += 1 }
            while holdsWatch { try await Task.sleep(for: .milliseconds(20)) }
        }
        if request.httpMethod == "GET", holdsWatchReads {
            lock.withLock { state.held += 1 }
            while holdsWatchReads { try await Task.sleep(for: .milliseconds(20)) }
        }
        guard let (status, data) = answer(request, body: request.httpBody ?? Data()) else { throw URLError(.networkConnectionLost) }
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    /// Nil when the answer is lost.
    private static func answer(_ request: URLRequest, body: Data) -> (Int, Data)? {
        lock.withLock {
            let path = request.url?.path ?? ""
            let isEntries = path.contains("entries")
            let isShare = path.contains("ShareWebServices")
            guard isEntries || isShare else { return (200, Data("[]".utf8)) }
            state.requests += 1
            guard state.mode != .down else { return nil }
            if state.mode == .loginPage { return (200, Data("<html></html>".utf8)) }
            if state.mode == .otherEntries { return (200, Data(#"[{"type":"sgv","date":1000},null]"#.utf8)) }
            let isUpload = path.contains("entries") || path.contains("PostReceiverEgvRecords")
            if isUpload, [.outage, .tooManyRequests, .noReceiver].contains(state.mode) {
                state.failedUploads += 1
                if state.mode == .tooManyRequests { return (429, Data(#"{"Code":"TooManyRequests"}"#.utf8)) }
                return state.mode == .outage ? (503, Data()) : (500, Data(#"{"Code":"MonitoredReceiverNotAssigned"}"#.utf8))
            }
            if isShare { return answerShare(path, body) }
            if request.httpMethod == "DELETE" {
                state.deleteHosts.append(request.url?.host ?? "")
                // Like Nightscout, it looks for the time and type, and not for an id.
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let dates = query.filter { $0.name == "find[date][$in][]" }.compactMap { Double($0.value ?? "") }.map { Date(timeIntervalSince1970: $0 / 1000) }
                dates.forEach { state.nightscout[$0] = nil }
                return (200, Data(#"{"n":\#(dates.count)}"#.utf8))
            }
            guard request.httpMethod == "POST" else {
                if state.mode == .answerLost { return nil }
                return (200, (try? JSONSerialization.data(withJSONObject: state.nightscout.values.map(\.json))) ?? Data())
            }
            let entries = ((try? JSONSerialization.jsonObject(with: body)) as? [[String: Any]] ?? []).filter { $0["type"] as? String == "sgv" }
            guard !entries.isEmpty else { return (200, Data("[]".utf8)) }
            if let limit = state.failsAfterPosts, state.nightscoutPosts.count >= limit { return (500, Data()) }
            if !state.neverAccepted.isDisjoint(with: entries.compactMap(date)) { return (400, Data()) }
            state.hosts.insert(request.url?.host ?? "")
            state.nightscoutPosts.append(entries.compactMap { entry in date(entry).map { ($0, entry["_id"] != nil) } })
            for entry in entries {
                guard let date = date(entry) else { continue }
                let id = entry["_id"] as? String
                if let old = state.nightscout[date], let id, old.id != id { return (500, Data()) }
                state.nightscout[date] = (id ?? state.nightscout[date]?.id, entry)
            }
            return state.mode == .answerLost ? nil : (200, body)
        }
    }

    private static func date(_ entry: [String: Any]) -> Date? {
        (entry["date"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }

    private static func answerShare(_ path: String, _ body: Data) -> (Int, Data)? {
        guard path.contains("PostReceiverEgvRecords") else { return (200, Data("\"\(UUID().uuidString)\"".utf8)) }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let dates = (json?["Egvs"] as? [[String: Any]] ?? []).compactMap { entry -> Date? in
            (entry["ST"] as? String).flatMap { Double($0.filter(\.isNumber)) }.map { Date(timeIntervalSince1970: $0 / 1000) }
        }
        if state.isShareSessionExpired {
            state.isShareSessionExpired = false
            return (500, Data(#"{"Code":"SessionNotValid"}"#.utf8))
        }
        if state.reportsKnownFirst, !state.share.isDisjoint(with: dates) { return (500, Data(#"{"Code":"DuplicateEgvPosted"}"#.utf8)) }
        if !state.neverAccepted.isDisjoint(with: dates) { return (500, Data(#"{"Code":"InvalidArgument"}"#.utf8)) }
        state.sharePosts.append(dates)
        guard state.share.isDisjoint(with: dates) else { return (500, Data(#"{"Code":"DuplicateEgvPosted"}"#.utf8)) }
        state.share.formUnion(dates)
        state.shareValues += (json?["Egvs"] as? [[String: Any]] ?? []).compactMap { ($0["Value"] as? NSNumber)?.intValue }
        return state.mode == .answerLost ? nil : (200, Data())
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".invalid") == true || request.url?.path.contains("ShareWebServices") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer.prefix(count)) }
            stream.close()
        }
        let answer = Self.answer(request, body: data)
        let path = request.url?.path ?? ""
        if request.httpMethod == "POST", path.contains("entries") || path.contains("PostReceiverEgvRecords") {
            let action = Self.lock.withLock { () -> (() -> Void)? in
                defer { Self.state.duringNextPost = nil }
                return Self.state.duringNextPost
            }
            if let action { DispatchQueue.main.sync(execute: action) }
        }
        if request.httpMethod == "DELETE" {
            let action = Self.lock.withLock { () -> (() -> Void)? in
                defer { Self.state.duringNextDelete = nil }
                return Self.state.duringNextDelete
            }
            if let action { DispatchQueue.main.sync(execute: action) }
        }
        guard let (status, body) = answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
