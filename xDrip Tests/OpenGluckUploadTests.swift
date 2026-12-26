//
//  OpenGluckUploadTests.swift
//  xdripTests
//

import AVFoundation
import CoreData
import Security
import UserNotifications
import XCTest
@testable import xdrip

final class OpenGluckUploadTests: XCTestCase {
    /// Aligned on a 5-minute slot, with a fraction of a second as sent by real sensors.
    private let start = Date(timeIntervalSince1970: 1_798_000_200.4)
    private var directory: URL!
    private var hostname: String!
    private var suite: String!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        hostname = "\(UUID().uuidString.lowercased()).example"
        suite = "OpenGluckUploadTests-\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.openGluck",
                       kSecAttrAccount: hostname!] as CFDictionary)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func minute(_ minute: Double) -> Date { start.addingTimeInterval(minute * 60) }

    // MARK: - Selection

    func testSelectionHasOneHistoricPerSlotAndRecentScans() {
        let readings = (0..<60).map { minute(Double($0)) }
        let (historics, scans) = OpenGluckRecordSelection.split(readings.shuffled(), now: minute(60), timeStamp: { $0 })
        XCTAssertEqual(historics, stride(from: 0, through: 40, by: 5).map { minute($0) })
        XCTAssertEqual(scans, (41..<60).map { minute(Double($0)) })
    }

    func testSelectionDoesNotDependOnWhichReadingsAreLoaded() {
        // 59.7 seconds apart, so that readings drift across the slots
        let readings = (0..<1440).map { start.addingTimeInterval(Double($0) * 59.7) }
        let now = readings.last!.addingTimeInterval(5)
        let all = OpenGluckRecordSelection.split(readings, now: now, timeStamp: { $0 })
        for offset in [1, 7, 333, 1000] {
            let from = OpenGluckRecordSelection.slotStart(of: readings[offset])
            let part = OpenGluckRecordSelection.split(readings.filter { $0 >= from }, now: now, timeStamp: { $0 })
            XCTAssertEqual(part.historics, all.historics.filter { $0 >= from })
            XCTAssertEqual(part.scans, all.scans)
        }
    }

    func testMinutesThatComeSlightlyEarlyAreKept() {
        let readings = (0..<100).map { start.addingTimeInterval(Double($0) * 58) }
        XCTAssertEqual(OpenGluckRecordSelection.distinct(readings.reversed(), timeStamp: { $0 }), readings)
        XCTAssertEqual(OpenGluckRecordSelection.distinct([start, start.addingTimeInterval(4)], timeStamp: { $0 }), [start])
    }

    func testOnlyScansWhenAllReadingsAreRecent() {
        let (historics, scans) = OpenGluckRecordSelection.split([minute(0), minute(1)], now: minute(2), timeStamp: { $0 })
        XCTAssertEqual(historics, [])
        XCTAssertEqual(scans, [minute(0), minute(1)])
    }

    func testFiveMinuteSensorKeepsBothReadingsOfASlot() {
        let readings = [start.addingTimeInterval(1), start.addingTimeInterval(299), start.addingTimeInterval(601)]
        XCTAssertEqual(OpenGluckRecordSelection.split(readings, now: minute(60), timeStamp: { $0 }).historics, readings)
    }

    // MARK: - iPhone

    func testHostnameIsCleanedUp() {
        let normalized = DirectWatchOpenGluckConfiguration.normalizedHostname
        for value in ["my.server.com", " my.server.com \n", "https://my.server.com", "HTTPS://my.server.com//"] {
            XCTAssertEqual(normalized(value), "my.server.com")
        }
        XCTAssertEqual(normalized("http://192.168.1.2:8080/"), "http://192.168.1.2:8080")
        XCTAssertEqual(normalized("my.server.com:8443/og"), "my.server.com:8443/og")
        for value in [nil, "", " ", "https://", "my server.com", "https://https://my.server.com", "my.server.com?a=b"] {
            XCTAssertNil(normalized(value), value ?? "nil")
        }
        XCTAssertEqual(DirectWatchOpenGluckConfiguration.normalizedToken(" abc\n"), "abc")
        XCTAssertNil(DirectWatchOpenGluckConfiguration.normalizedToken(" "))
    }

    func testLowIsLoggedForThirtyMinutes() {
        XCTAssertFalse(OpenGluckLoggedLow.covers(start, in: []))
        XCTAssertTrue(OpenGluckLoggedLow.covers(minute(30), in: [start]))
        XCTAssertFalse(OpenGluckLoggedLow.covers(minute(31), in: [start]))
        XCTAssertFalse(OpenGluckLoggedLow.covers(minute(-1), in: [start]))
    }

    func testWaitStopsWhenTheServerDoesNotAnswer() async {
        let begin = Date()
        await OpenGlückManager.wait(atMost: 0.2) { try? await Task.sleep(nanoseconds: 3_000_000_000) }
        XCTAssertLessThan(Date().timeIntervalSince(begin), 2)
        await OpenGlückManager.wait(atMost: 30) {}
        XCTAssertLessThan(Date().timeIntervalSince(begin), 5)
    }

    func testPhoneUploadStartCoversLateReadings() {
        let now = minute(600)
        let slot = OpenGluckRecordSelection.slotStart
        XCTAssertEqual(OpenGlückManager.uploadStart(latest: nil, lateSince: nil, now: now), slot(now.addingTimeInterval(-86400)))
        XCTAssertEqual(OpenGlückManager.uploadStart(latest: minute(580), lateSince: nil, now: now), slot(minute(560)))
        XCTAssertEqual(OpenGlückManager.uploadStart(latest: minute(580), lateSince: minute(599), now: now), slot(minute(560)))
        XCTAssertEqual(OpenGlückManager.uploadStart(latest: minute(580), lateSince: minute(3), now: now), slot(minute(3)))
        // the iPhone was offline for two days
        XCTAssertEqual(OpenGlückManager.uploadStart(latest: minute(600 - 2880), lateSince: nil, now: now), slot(minute(580 - 2880)))
        XCTAssertEqual(OpenGlückManager.uploadStart(latest: .distantPast, lateSince: nil, now: now), slot(now.addingTimeInterval(-7 * 86400)))
    }

    func testPhoneSendsSettingsAndHandoffAcceptsThem() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(3.0, forKey: DirectWatchSettings.revisionKey)
        defaults.openGlückHostname = hostname
        defaults.openGlückToken = "secret"
        XCTAssertFalse(DirectWatchPhoneSettings.openGluckConfiguration(defaults, cloudUploadEnabled: true, deviceID: "phone").0.enabled)
        defaults.openGlückEnabled = true
        XCTAssertNil(DirectWatchPhoneSettings.openGluckConfiguration(defaults, cloudUploadEnabled: false, deviceID: "phone").1)

        let (configuration, credentials) = DirectWatchPhoneSettings.openGluckConfiguration(defaults, cloudUploadEnabled: true, deviceID: "phone")
        XCTAssertTrue(configuration.enabled)
        XCTAssertFalse(configuration.uploadsGlucoseRecords)
        XCTAssertEqual(configuration.deviceID, "phone")
        XCTAssertEqual(configuration.revision, 3)
        XCTAssertEqual(credentials?.token, "secret")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self).contains("secret"))

        let nightscout = DirectWatchNightscoutConfiguration(version: 1, revision: 3, enabled: false, destination: nil,
                                                            schedule: nil, enabledSince: start)
        var settings = DirectWatchMessages.GrantRequest.Settings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil),
            nightscout: nightscout, credentials: nil, openGluck: configuration, openGluckCredentials: credentials)
        XCTAssertTrue(settings.isValid)
        let restored = try JSONDecoder().decode(DirectWatchMessages.GrantRequest.Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.openGluck, configuration)
        XCTAssertEqual(restored.openGluckCredentials, credentials)
        settings.openGluckCredentials = nil
        XCTAssertTrue(settings.isValid, "OpenGlück settings must never prevent a handoff")
    }

    func testPhoneAlwaysUploadsWatchReadings() throws {
        XCTAssertTrue(DirectWatchUploadRouting.shouldUploadFromPhone(service: .openGluck, watchNightscoutOwned: true, watchDexcomShareOwned: true))
        var sample = reading(0)
        sample.watchOpenGluckOwned = true
        let restored = try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(sample))
        XCTAssertEqual(restored.watchOpenGluckOwned, true)
    }

    // MARK: - Watch

    @MainActor private final class Server {
        var requests: [URLRequest] = []
        var status = 200
        var isOffline = false
        var answer = #"{"success":true,"revision":1}"#

        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            requests.append(request)
            if isOffline { throw URLError(.notConnectedToInternet) }
            return (Data(answer.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        func body(_ index: Int) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[index].httpBody)) as? [String: Any])
        }

        /// e.g. "scan 100"
        func records(_ index: Int) throws -> [String] {
            try XCTUnwrap(body(index)["glucose-records"] as? [[String: Any]]).map { "\($0["record_type"]!) \($0["mgDl"]!)" }
        }
    }

    @MainActor private final class Clock { var now = Date() }

    private func reading(_ index: Int) -> DirectWatchBgReading {
        DirectWatchBgReading(id: "reading-\(index)", physicalSensorSessionId: "sensor", timeStamp: minute(Double(index)),
                             mgDl: Double(100 + index), overlapWindow: 30, watchCollectedAt: minute(Double(index)))
    }

    @MainActor private func uploader(_ server: Server, clock: Clock, collected: @escaping () -> [DirectWatchBgReading] = { [] })
        -> DirectWatchOpenGluckUploader {
        let uploader = DirectWatchOpenGluckUploader(directory: directory, now: { clock.now }, send: { try server.send($0) })
        uploader.collectedReadings = { collected().map { .init(id: $0.id, timeStamp: $0.timeStamp, mgDl: $0.mgDl) } }
        return uploader
    }

    private func configuration(revision: Double = 1, glucoseRecords: Bool = true, token: String = "token") throws -> [String: Any] {
        let configuration = DirectWatchOpenGluckConfiguration(version: 1, revision: revision, enabled: true, hostname: hostname,
            uploadsGlucoseRecords: glucoseRecords, deviceID: "phone", enabledSince: start)
        return [DirectWatchUploadSettings.openGluckConfigurationKey: try JSONEncoder().encode(configuration),
                DirectWatchUploadSettings.openGluckCredentialsKey: try JSONEncoder().encode(DirectWatchOpenGluckCredentials(token: token))]
    }

    @MainActor private func add(_ index: Int, to uploader: DirectWatchOpenGluckUploader, clock: Clock) async throws {
        clock.now = minute(Double(index)).addingTimeInterval(2)
        XCTAssertTrue(uploader.stageReading(reading(index)))
        uploader.reconcileStagedReadings(committedIDs: ["reading-\(index)"])
        uploader.retryPendingUploads()
        try await wait(uploader)
    }

    @MainActor private func wait(_ uploader: DirectWatchOpenGluckUploader) async throws {
        for _ in 0..<200 where uploader.isUploading { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(uploader.isUploading)
    }

    @MainActor func testWatchReadsLoggedLows() async throws {
        let server = Server()
        let uploader = uploader(server, clock: Clock())
        var lows = await uploader.fetchLoggedLows(timeout: 5)
        XCTAssertNil(lows, "not configured")
        uploader.receiveConfiguration(try configuration())

        server.answer = #"{"revision":1,"low-records":["#
            + #"{"id":"a","timestamp":"2026-12-25T10:00:00.250000+01:00","sugar_in_grams":10,"deleted":false},"#
            + #"{"id":"b","timestamp":"2026-12-25T09:30:00+00:00","sugar_in_grams":10,"deleted":true}]}"#
        let expected = [try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-25T09:00:00Z"))]
        lows = await uploader.fetchLoggedLows(timeout: 5)
        XCTAssertEqual(lows, expected)
        let request = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(request.url?.path, "/opengluck/last")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")

        server.isOffline = true
        lows = await uploader.fetchLoggedLows(timeout: 5)
        XCTAssertNil(lows)
        XCTAssertEqual(uploader.loggedLows, expected, "keep what was received earlier")

        (server.isOffline, server.status) = (false, 500)
        lows = await uploader.fetchLoggedLows(timeout: 5)
        XCTAssertNil(lows)
    }

    @MainActor func testWatchDoesNotWaitForAServerThatDoesNotAnswer() async throws {
        let uploader = DirectWatchOpenGluckUploader(directory: directory, send: { _ in
            try await Task.sleep(nanoseconds: 20_000_000_000)
            throw URLError(.timedOut)
        })
        uploader.receiveConfiguration(try configuration())
        let begin = Date()
        let lows = await uploader.fetchLoggedLows(timeout: 0.2)
        XCTAssertNil(lows)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 5)
    }

    /// Returns what happened to the alert: a scheduled delay, or -1 when it is cancelled.
    @MainActor private func lowAlert(known: [Date] = [], answer: [Date]?, answersAfter: TimeInterval = 1,
                                     wanted: Bool = true) async throws -> [TimeInterval] {
        let clock = Clock()
        clock.now = minute(10)
        var events: [TimeInterval] = [], asked = false
        let gate = DirectWatchLowAlertGate(now: { clock.now })
        gate.raise(measuredAt: minute(10), knownLows: known) {
            clock.now += answersAfter
            asked = true
            return answer
        } isStillWanted: { wanted } schedule: { events.append($0) } cancel: { events.append(-1) }
        for _ in 0..<200 where !asked { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        return events
    }

    @MainActor func testWatchLowAlertAsksOpenGluck() async throws {
        let fallback = DirectWatchLowAlertGate.fallbackDelay
        XCTAssertGreaterThan(fallback, DirectWatchLowAlertGate.timeout)
        let logged = [minute(0)]
        var events = try await lowAlert(answer: logged)
        XCTAssertEqual(events, [fallback, -1], "logged: cancelled before it is presented")
        events = try await lowAlert(answer: [])
        XCTAssertEqual(events, [fallback, 0], "not logged: presented at once")
        events = try await lowAlert(answer: nil)
        XCTAssertEqual(events, [fallback, 0], "no answer: presented")
        events = try await lowAlert(known: logged, answer: nil)
        XCTAssertEqual(events, [-1], "no answer, but known to be logged: silent")
        events = try await lowAlert(known: logged, answer: [])
        XCTAssertEqual(events, [0], "deleted in the meantime: presented")
        events = try await lowAlert(answer: [], answersAfter: 60)
        XCTAssertEqual(events, [fallback], "suspended: presented by watchOS, and only once")
        events = try await lowAlert(answer: [], wanted: false)
        XCTAssertEqual(events, [fallback, -1], "the iPhone is back")
    }

    @MainActor func testWatchLowAlertAsksOnceButIsNotBlockedAfterSuspension() async throws {
        let clock = Clock()
        var asked = 0, scheduled = 0
        let gate = DirectWatchLowAlertGate(now: { clock.now })
        let raise = {
            gate.raise(measuredAt: clock.now, knownLows: []) {
                asked += 1
                try? await Task.sleep(nanoseconds: 300_000_000)
                return []
            } isStillWanted: { true } schedule: { _ in scheduled += 1 } cancel: {}
        }
        raise()
        raise()
        XCTAssertEqual(scheduled, 1)
        clock.now += 60
        raise()
        XCTAssertEqual(scheduled, 2)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(scheduled, 3, "only the last one is raised after the answer")
    }

    @MainActor func testWatchSendsSameRecordsAsThePhone() async throws {
        let server = Server(), clock = Clock()
        var collected: [DirectWatchBgReading] = []
        let uploader = uploader(server, clock: clock) { collected }
        uploader.receiveConfiguration(try configuration())
        // The iPhone got the first two readings before it went away.
        collected = [reading(0), reading(1)]
        for index in 2...40 {
            collected.append(reading(index))
            try await add(index, to: uploader, clock: clock)
        }

        XCTAssertEqual(server.requests.count, 39)
        XCTAssertEqual(server.requests[0].url?.absoluteString, "https://\(hostname!)/opengluck/upload")
        XCTAssertEqual(server.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer token")
        let first = try server.body(0)
        XCTAssertEqual(first["device"] as? [String: String], ["model_name": "xdripswift", "device_id": "phone"])
        XCTAssertEqual((first["current-cgm-device-properties"] as? [String: Any])?["real-time-interval"] as? Int, 60)
        XCTAssertEqual((first["glucose-records"] as? [[String: Any]])?.first?["timestamp"] as? String,
                       ISO8601DateFormatter().string(from: minute(2)))

        let records = try server.requests.indices.map { try server.records($0) }
        // Every minute is a scan, once.
        XCTAssertEqual(records.flatMap { $0 }.filter { $0.hasPrefix("scan") }, (2...40).map { "scan \(100 + $0)" })
        // Historic records are those the iPhone selects, including the first slot whose first reading the iPhone had.
        let expected = OpenGluckRecordSelection.split(collected, now: clock.now, timeStamp: \.timeStamp).historics
        XCTAssertEqual(records.flatMap { $0 }.filter { $0.hasPrefix("historic") }, expected.map { "historic \(Int($0.mgDl))" })
        XCTAssertEqual(expected.map(\.mgDl), [100, 105, 110, 115, 120])
        XCTAssertEqual(uploader.pendingCount, 0)
    }

    @MainActor func testWatchSendsBothHistoricsOfASlot() async throws {
        let server = Server(), clock = Clock()
        let dates = [1.0, 299, 601].map { start.addingTimeInterval($0) }
        let readings = dates.enumerated().map {
            DirectWatchBgReading(id: "\($0.offset)", physicalSensorSessionId: "sensor", timeStamp: $0.element, mgDl: Double(100 + $0.offset), overlapWindow: 150)
        }
        let uploader = uploader(server, clock: clock) { readings }
        uploader.receiveConfiguration(try configuration())
        for reading in readings { XCTAssertTrue(uploader.stageReading(reading)) }
        uploader.reconcileStagedReadings(committedIDs: ["0", "1", "2"])
        // each reading becomes old enough in turn
        for date in dates {
            clock.now = date.addingTimeInterval(OpenGluckRecordSelection.historicAge + 1)
            uploader.retryPendingUploads()
            try await wait(uploader)
        }
        XCTAssertEqual(try server.requests.indices.flatMap { try server.records($0) },
                       ["historic 100", "scan 101", "scan 102", "historic 101", "historic 102"])
    }

    @MainActor func testWatchCatchesUpAfterBeingOffline() async throws {
        let server = Server(), clock = Clock()
        var collected: [DirectWatchBgReading] = []
        let uploader = uploader(server, clock: clock) { collected }
        uploader.receiveConfiguration(try configuration())
        server.isOffline = true
        for index in 0..<60 {
            collected.append(reading(index))
            try await add(index, to: uploader, clock: clock)
        }
        XCTAssertEqual(uploader.readingStatus(forId: "reading-0"), .error)
        XCTAssertEqual(uploader.pendingCount, 60)

        server.isOffline = false
        collected.append(reading(60))
        try await add(60, to: uploader, clock: clock)
        XCTAssertEqual(try server.records(server.requests.count - 1),
                       stride(from: 100, through: 140, by: 5).map { "historic \($0)" } + (141...160).map { "scan \($0)" })
        XCTAssertEqual(uploader.pendingCount, 0)
        XCTAssertEqual(uploader.readingStatus(forId: "reading-0"), .uploaded)
        XCTAssertEqual(uploader.readingStatus(forId: "reading-1"), .notTracked, "it was not sent, so don't tell it was")
        XCTAssertEqual(uploader.readingStatus(forId: "reading-60"), .uploaded)
    }

    @MainActor func testWatchStopsOnceThePhoneSavedTheReadings() async throws {
        let server = Server(), clock = Clock()
        var collected: [DirectWatchBgReading] = []
        let uploader = uploader(server, clock: clock) { collected }
        uploader.receiveConfiguration(try configuration())
        collected.append(reading(0))
        try await add(0, to: uploader, clock: clock)
        server.isOffline = true
        collected.append(reading(1))
        try await add(1, to: uploader, clock: clock)
        XCTAssertEqual(uploader.pendingCount, 1)

        uploader.phoneSavedReadings(["reading-0", "reading-1"])
        XCTAssertEqual(uploader.pendingCount, 0)
        XCTAssertEqual(uploader.readingStatus(forId: "reading-0"), .uploaded)
        server.isOffline = false
        let sent = server.requests.count
        clock.now = minute(60)
        uploader.retryPendingUploads()
        XCTAssertFalse(uploader.isUploading)
        XCTAssertEqual(server.requests.count, sent, "raw values must not replace those of the iPhone")
    }

    @MainActor func testWatchSendsOnlyInstantRecordsWhenUploadIsOff() async throws {
        let server = Server(), clock = Clock()
        let uploader = uploader(server, clock: clock)
        uploader.receiveConfiguration(try configuration(glucoseRecords: false))
        try await add(0, to: uploader, clock: clock)
        clock.now = minute(60)
        uploader.retryPendingUploads()
        XCTAssertEqual(server.requests.map { $0.url?.path }, ["/opengluck/instant-glucose/upload"])
        let record = try XCTUnwrap((server.body(0)["instant-glucose-records"] as? [[String: Any]])?.first)
        XCTAssertEqual(record["mgDl"] as? Int, 100)
        XCTAssertEqual(record["device_id"] as? String, "phone")
        XCTAssertEqual(record["model_name"] as? String, "xdripswift")
        XCTAssertEqual(uploader.readingStatus(forId: "reading-0"), .uploaded)
    }

    @MainActor func testWatchKeepsItsQueueAfterARestart() async throws {
        let server = Server(), clock = Clock()
        server.isOffline = true
        let original = uploader(server, clock: clock)
        original.receiveConfiguration(try configuration())
        try await add(0, to: original, clock: clock)
        XCTAssertTrue(original.stageReading(reading(1)))
        XCTAssertTrue(original.stageReading(reading(2)))

        // The collector saved reading 1, but was stopped before it saved reading 2.
        let restored = uploader(server, clock: clock)
        XCTAssertTrue(restored.isReady(forRevision: 1))
        restored.reconcileStagedReadings(committedIDs: ["reading-0", "reading-1"])
        XCTAssertEqual(restored.pendingCount, 2)
        server.isOffline = false
        restored.retryPendingUploads()
        try await wait(restored)
        XCTAssertEqual(try server.records(server.requests.count - 1), ["scan 100", "scan 101"])
    }

    @MainActor func testWatchWaitsForANewTokenWhenRejected() async throws {
        let server = Server(), clock = Clock()
        server.status = 401
        let uploader = uploader(server, clock: clock)
        uploader.receiveConfiguration(try configuration())
        try await add(0, to: uploader, clock: clock)
        try await add(1, to: uploader, clock: clock)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(uploader.readingStatus(forId: "reading-0"), .error)

        server.status = 200
        uploader.receiveConfiguration(try configuration(revision: 2, token: "new"))
        try await wait(uploader)
        XCTAssertEqual(server.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer new")
        XCTAssertEqual(uploader.pendingCount, 0)
        // An older configuration that arrives late is ignored.
        uploader.receiveConfiguration(try configuration(revision: 1))
        XCTAssertTrue(uploader.isReady(forRevision: 2))
    }

    @MainActor func testWatchOnlyOwnsReadingsWhenThePhoneCannotGetThem() async throws {
        let server = Server(), clock = Clock()
        let uploader = uploader(server, clock: clock)
        XCTAssertFalse(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: false, phoneSyncDisabled: false))
        uploader.receiveConfiguration(try configuration())
        XCTAssertTrue(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: false, phoneSyncDisabled: false))
        XCTAssertTrue(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: true, phoneSyncDisabled: true))
        XCTAssertFalse(uploader.shouldOwnNewReading(collectedAt: start, phoneReachable: true, phoneSyncDisabled: false))
        uploader.collectionAllowsUpload = { false }
        try await add(0, to: uploader, clock: clock)
        XCTAssertEqual(server.requests.count, 0)
    }
}

/// A low that the user already logged must be completely silent, any other low must be raised.
final class LowAlertSilencingTests: XCTestCase {
    private final class Silencer: LowAlertSilencing {
        var canSilenceLowAlerts = true
        var asked = 0
        private var answer: CheckedContinuation<Bool, Never>?

        @MainActor func shouldDismissLow(at date: Date) async -> Bool {
            asked += 1
            return await withCheckedContinuation { answer = $0 }
        }

        @MainActor func reply(_ dismiss: Bool) async throws {
            for _ in 0..<200 where answer == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            try XCTUnwrap(answer).resume(returning: dismiss)
            answer = nil
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private final class Audio: AlarmAudioPlaying {
        var numberOfLoops = 0
        weak var delegate: AVAudioPlayerDelegate?
        func play() -> Bool { true }
        func pause() {}
        func stop() {}
    }

    private let center = TestAlertNotificationCenter()
    private let silencer = Silencer()
    private var core: CoreDataManager!
    private var reading: BgReading!
    private var sounds = 0

    @MainActor private func makeManager(_ kind: AlertKind = .low, value: Double = 60) -> AlertManager {
        let keys = [UserDefaults.Key.isMaster.rawValue, UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        addTeardownBlock {
            for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
        }
        UserDefaults.standard.isMaster = true
        UserDefaults.standard.snoozeAllAlertsUntilDate = nil
        core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        for entry in AlertEntriesAccessor(coreDataManager: core).getAllEntries(forAlertKind: nil, alertTypesAccessor: AlertTypesAccessor(coreDataManager: core)) {
            entry.isDisabled = entry.alertkind != Int16(kind.rawValue)
            guard !entry.isDisabled else { continue }
            entry.value = 70
            entry.alertType.enabled = true
            entry.alertType.overridemute = true
            entry.alertType.repeatSound = false
            entry.alertType.vibrate = false
            entry.alertType.soundname = "xDrip"
        }
        reading = BgReading(timeStamp: Date(), sensor: nil, calibration: nil, rawData: value, deviceName: nil, nsManagedObjectContext: core.mainManagedObjectContext)
        reading.calculatedValue = value
        let sound = SoundPlayer(activateSession: { $0(nil) }, makePlayer: { [unowned self] _ in
            self.sounds += 1
            return Audio()
        }, scheduleVibration: { _ in {} })
        return AlertManager(coreDataManager: core, soundPlayer: sound, lowAlertSilencer: silencer, notificationCenter: center)
    }

    private func isRaised(_ kind: AlertKind = .low) async -> Bool {
        await center.pendingNotificationRequests().contains { $0.identifier == kind.notificationIdentifier() }
    }

    @MainActor func testLoggedLowIsCompletelySilent() async throws {
        let manager = makeManager()
        XCTAssertTrue(manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60))
        XCTAssertEqual(sounds, 0, "the sound must wait for the answer")
        try await silencer.reply(true)
        let raised = await isRaised()
        XCTAssertFalse(raised)
        XCTAssertEqual(sounds, 0)
        XCTAssertTrue(manager.getSnoozeParameters(alertKind: .low).getSnoozeValue().isSnoozed)
    }

    @MainActor func testOtherLowIsRaisedOnce() async throws {
        let manager = makeManager()
        _ = manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60)
        _ = manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60)
        try await silencer.reply(false)
        let raised = await isRaised()
        XCTAssertTrue(raised)
        XCTAssertEqual(sounds, 1)
        XCTAssertEqual(silencer.asked, 1)
    }

    @MainActor func testLowSnoozedWhileWaitingIsNotRaised() async throws {
        let manager = makeManager()
        _ = manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60)
        manager.snooze(alertKind: .low, snoozePeriodInMinutes: 60, response: nil)
        try await silencer.reply(false)
        var raised = await isRaised()
        XCTAssertFalse(raised)

        manager.unSnooze(alertKind: .low)
        _ = manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60)
        UserDefaults.standard.snoozeAllAlertsUntilDate = Date().addingTimeInterval(3600)
        try await silencer.reply(false)
        raised = await isRaised()
        XCTAssertFalse(raised)
        XCTAssertEqual(sounds, 0)
    }

    @MainActor func testUrgentLowAndLowWithoutOpenGluckDoNotWait() async throws {
        var manager = makeManager(.verylow)
        _ = manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60)
        var raised = await isRaised(.verylow)
        XCTAssertTrue(raised)
        XCTAssertEqual(sounds, 1)

        silencer.canSilenceLowAlerts = false
        manager = makeManager(.low)
        _ = manager.checkAlerts(maxAgeOfLastBgReadingInSeconds: 60)
        raised = await isRaised()
        XCTAssertTrue(raised)
        XCTAssertEqual(sounds, 2)
        XCTAssertEqual(silencer.asked, 0)
    }
}
