//
//  DirectWatchDexcomShareUploader.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 26/11/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CryptoKit
import Foundation
import Security

#if os(iOS)
@testable import xdrip
#endif

/// Uploads Watch-owned readings to Dexcom Share. Store credentials in Keychain and keep each reading
/// with the account, region and receiver selected at collection time.
@MainActor final class DirectWatchDexcomShareUploader {
    // MARK: - Properties

    private static let configurationKey = DirectWatchUploadSettings.dexcomShareConfigurationKey
    private static let credentialsKey = DirectWatchUploadSettings.dexcomShareCredentialsKey
    private static let keychainService = "xdrip.directWatch.dexcomShare"
    private static let maximumPendingReadings = 2016
    private static let lookback: TimeInterval = 8 * 60 * 60

    var isReady: Bool { uploadStatus?.isReady == true }
    var pendingCount: Int { uploadStatus?.pending ?? 0 }
    private(set) var isUploading = false
    var onStatusChange: (() -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var collectionAllowsUpload: () -> Bool = { true }
    var returnedGrantReadingIDs: (DirectWatchPolicyControls.Grant.ID, Double) -> Set<String>? = { _, _ in nil }

    func isReady(forRevision revision: Double) -> Bool {
        store.configuration?.revision == revision && hasUsableConfiguration
    }

    private func mayDeliver(_ sampleID: String, configuration: DirectWatchDexcomShareConfiguration) -> Bool {
        if let grantID = configuration.returnedGrantID {
            return returnedGrantReadingIDs(grantID, configuration.revision)?.contains(sampleID) == true
        }
        return collectionAllowsUpload()
    }

    private struct Payload: Codable, Equatable, Sendable {
        let sampleID: String
        let date: Date
        let value: Int
        let trend: Int
        let direction: String

        var dictionary: [String: Any] {
            let milliseconds = Int64(floor(date.timeIntervalSince1970 * 1_000) / 1_000) * 1_000
            let shareDate = "/Date(\(milliseconds))/"
            return ["Trend": trend, "ST": shareDate, "DT": shareDate,
                    "Value": value, "direction": direction]
        }
    }

    private struct Delivery: Codable, Equatable, Sendable {
        let payload: Payload
        let baseURL: String
        let username: String
        let serialNumber: String
        /// Of an automatic handoff. The iPhone uploads it when the destination changes, so it never goes to the old one.
        var isAutomatic: Bool?
        var awaitingReadingCommit: Bool?
        var failures = 0
        var retryAt: Date?
        var uploadedAt: Date?
        var authenticationBlocked = false
        var error: String?
    }

    private struct Store: Codable, Equatable, Sendable {
        var configuration: DirectWatchDexcomShareConfiguration?
        var credentialSaveFailedForRevision: Double?
        var deliveries: [String: Delivery] = [:]
        var lastError: String?
    }

    private struct Account: Equatable {
        let baseURL: String
        let username: String
    }

    private struct ShareError: Error {
        let code: String
        var status: Int? = nil
    }

    private let storeURL: URL
    private let sendRequest: @MainActor (URLRequest) async throws -> (Data, URLResponse)
    private var store = Store()
    private var storageReadFailed = false
    private var session: (account: Account, id: String)?
    private var retryTask: Task<Void, Never>?
    private var pause = DirectWatchUploadPause()
    private var uploadStatus: DirectWatchUploadServiceStatus?

    // MARK: - Initialization

    init(directory: URL? = nil, send: @escaping @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }) {
        self.sendRequest = send
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        storeURL = base.appendingPathComponent("DirectWatchDexcomShareOutbox.json")
        readStore()
        publish()
    }

    /// Reading can fail for a moment, for example before the first unlock after a restart. Returns true when it works again.
    func readStoreAgain() -> Bool {
        guard storageReadFailed else { return false }
        readStore()
        publish()
        return !storageReadFailed
    }

    /// They were in a queue that was damaged. Not while it can't be read for a moment.
    var hasNoSettings: Bool { !storageReadFailed && store.configuration == nil }

    var settingsRevision: Double? { store.configuration.flatMap { $0.returnedGrantID == nil ? $0.revision : nil } }

    private func readStore() {
        do {
            store = try JSONDecoder().decode(Store.self, from: Data(contentsOf: storeURL))
            storageReadFailed = false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch has no outbox yet.
            store = Store()
            storageReadFailed = false
        } catch is DecodingError where DirectWatchSettings.setAside(storeURL) {
            // It would never be readable. The iPhone uploads what was not sent.
            store = Store()
            storageReadFailed = false
        } catch {
            storageReadFailed = true
            store.lastError = "Saved Dexcom Share upload queue could not be read"
        }
    }

    // MARK: - Configuration and queue

    private var hasUsableConfiguration: Bool {
        guard let configuration = store.configuration, configuration.enabled,
              configuration.revision != store.credentialSaveFailedForRevision,
              let baseURL = configuration.baseURL, let username = configuration.username,
              let serial = configuration.serialNumber, !serial.isEmpty else { return false }
        return loadCredentials(baseURL: baseURL, username: username) != nil
    }

    var canAcceptNewReading: Bool { pendingCount < Self.maximumPendingReadings }
    var isConfiguredToUpload: Bool { store.configuration?.enabled == true }
    var scheduleIsActive: Bool { store.configuration?.scheduleIsOn(at: .now) ?? false }

    func hasOtherDestination(than payload: [String: Any]) -> Bool {
        guard let current = store.configuration, current.enabled, let next = Self.configuration(in: payload) else { return false }
        return (current.baseURL, current.username, current.serialNumber) != (next.baseURL, next.username, next.serialNumber)
    }

    static func configuration(in payload: [String: Any]) -> DirectWatchDexcomShareConfiguration? {
        guard let data = payload[configurationKey] as? Data, data.count <= 4096,
              let next = try? JSONDecoder().decode(DirectWatchDexcomShareConfiguration.self, from: data),
              next.version == DirectWatchDexcomShareConfiguration.version,
              next.revision.isFinite, next.revision > 0,
              next.baseURL == nil || normalizedBaseURL(next.baseURL) == next.baseURL else { return nil }
        return next
    }

    @discardableResult
    func receiveConfiguration(_ payload: [String: Any], requirePersistence: Bool = false) -> Bool {
        guard !storageReadFailed, let next = Self.configuration(in: payload) else { return false }
        if let current = store.configuration, next.revision < current.revision { return false }
        let credentials = (payload[Self.credentialsKey] as? Data).flatMap { data -> DirectWatchDexcomShareCredentials? in
            guard data.count <= 4096 else { return nil }
            return try? JSONDecoder().decode(DirectWatchDexcomShareCredentials.self, from: data)
        }
        let previous = store.configuration
        let savedCredentials = next.baseURL.flatMap { baseURL in
            next.username.flatMap { loadCredentials(baseURL: baseURL, username: $0) }
        }
        let credentialsChanged = next.enabled && credentials != savedCredentials
        let hadCredentialSaveFailure = store.credentialSaveFailedForRevision != nil
        guard previous != next || credentialsChanged || hadCredentialSaveFailure else {
            guard !requirePersistence || save() else { return false }
            uploadNextReading()
            return true
        }

        if next.enabled {
            guard let baseURL = next.baseURL, let username = next.username,
                  let serial = next.serialNumber, !serial.isEmpty,
                  let credentials, credentials.username == username,
                  !credentialsChanged || saveCredentials(credentials, baseURL: baseURL, username: username) else {
                store.configuration = next
                dropAutomaticDeliveriesToOtherAccounts()
                store.credentialSaveFailedForRevision = next.revision
                store.lastError = "Dexcom Share credentials could not be saved"
                diagnose("Configuration not ready: credentials missing or Keychain write failed")
                _ = save()
                publish()
                return false
            }
        }
        if hadCredentialSaveFailure { store.lastError = nil }
        store.credentialSaveFailedForRevision = nil
        store.configuration = next
        dropAutomaticDeliveriesToOtherAccounts()
        if credentialsChanged, session?.account.baseURL == next.baseURL, session?.account.username == next.username {
            session = nil
        }
        if next.enabled && (credentialsChanged || hadCredentialSaveFailure || previous?.enabled != true
            || previous?.baseURL != next.baseURL || previous?.username != next.username || previous?.serialNumber != next.serialNumber) {
            // Queued readings retain their original account. Changes can unblock only that account's deliveries.
            for id in store.deliveries.keys where store.deliveries[id]?.baseURL == next.baseURL
                && store.deliveries[id]?.username == next.username {
                store.deliveries[id]?.authenticationBlocked = false
                store.deliveries[id]?.retryAt = nil
            }
        }
        diagnose("Configuration applied: enabled=\(next.enabled), scheduleActive=\(scheduleIsActive), pending=\(pendingCount)")
        let saved = save()
        if requirePersistence, !saved { store.credentialSaveFailedForRevision = next.revision }
        pause.allowAttempt()
        publish()
        uploadNextReading()
        return saved || !requirePersistence
    }

    /// Also the ones that were sent, because the new account doesn't have them. While Dexcom Share is off, a missing part is unknown.
    private func dropAutomaticDeliveriesToOtherAccounts() {
        guard let configuration = store.configuration else { return }
        func matches(_ old: String, _ new: String?) -> Bool { new.map { $0 == old } ?? !configuration.enabled }
        store.deliveries = store.deliveries.filter {
            $0.value.isAutomatic != true || (matches($0.value.baseURL, configuration.baseURL) && matches($0.value.username, configuration.username)
                && matches($0.value.serialNumber, configuration.serialNumber))
        }
    }

    func shouldOwnNewReading(collectedAt: Date, phoneReachable: Bool, phoneSyncDisabled: Bool) -> Bool {
        guard (!phoneReachable || phoneSyncDisabled), let configuration = store.configuration,
              configuration.returnedGrantID == nil else { return false }
        return DirectWatchUploadRouting.shouldOwnReading(enabled: configuration.enabled,
            configurationReady: hasUsableConfiguration, queueHasCapacity: canAcceptNewReading,
            collectedAt: collectedAt, enabledSince: configuration.enabledSince)
    }

    func stageReading(_ reading: DirectWatchBgReading, previous: () -> DirectWatchBgReading?) -> Bool {
        stageReading(id: reading.id, timeStamp: reading.timeStamp, mgDl: reading.effectiveGlucoseInMgDl, collectedAt: reading.watchCollectedAt,
                     isAutomatic: reading.isAutomatic) {
            previous().map { ($0.timeStamp, $0.effectiveGlucoseInMgDl) }
        }
    }

    /// Save the pending upload before the collector marks the reading as Watch-owned.
    /// Wait for the collector to save the reading before sending it.
    func stageReading(id: String, timeStamp: Date, mgDl: Double, collectedAt: Date?, isAutomatic: Bool? = nil,
                      previous: () -> (timeStamp: Date, mgDl: Double)?) -> Bool {
        guard let value = Int(exactly: mgDl.rounded()), let configuration = store.configuration, configuration.enabled,
              let baseURL = configuration.baseURL, let username = configuration.username,
              let serialNumber = configuration.serialNumber, !serialNumber.isEmpty,
              let credentials = loadCredentials(baseURL: baseURL, username: username),
              let collectedAt, isAutomatic == true || collectedAt >= configuration.enabledSince,
              store.deliveries[id] == nil else { return false }
        guard canAcceptNewReading else {
            store.lastError = "Dexcom Share upload queue is full"
            publish()
            return false
        }
        let slope: Double
        if let previousReading = previous() {
            let minutes = timeStamp.timeIntervalSince(previousReading.timeStamp) / 60
            slope = minutes > 0 && minutes <= 10 ? (mgDl - previousReading.mgDl) / minutes : 0
        } else {
            slope = 0
        }
        let trend = DirectWatchGlucoseTrend.classify(slopeMgDlPerMinute: slope)
        let payload = Payload(sampleID: id, date: timeStamp, value: value, trend: trend.ordinal, direction: trend.direction)
        store.deliveries[id] = Delivery(payload: payload, baseURL: baseURL, username: credentials.username,
            serialNumber: serialNumber, isAutomatic: isAutomatic, awaitingReadingCommit: true)
        guard save() else {
            store.deliveries.removeValue(forKey: id)
            publish()
            return false
        }
        pause.allowAttempt()
        return true
    }

    /// If the app stops between the two saves, keep only uploads whose ownership was saved by the collector.
    func reconcileStagedReadings(committedIDs: Set<String>) {
        let staged = store.deliveries.values.filter { $0.awaitingReadingCommit == true }.map(\.payload.sampleID)
        guard !staged.isEmpty else { return }
        for id in staged {
            if committedIDs.contains(id) { store.deliveries[id]?.awaitingReadingCommit = nil }
            else { store.deliveries.removeValue(forKey: id) }
        }
        _ = save()
        publish()
    }

    /// The iPhone has saved these readings and uploads the ones that were not sent. A request that is running may still finish.
    func giveBack(_ ids: Set<String>) {
        let waiting = ids.filter { store.deliveries[$0].map { $0.uploadedAt == nil } == true }
        guard !waiting.isEmpty else { return }
        for id in waiting { store.deliveries.removeValue(forKey: id) }
        if store.deliveries.values.allSatisfy({ $0.error == nil || $0.uploadedAt != nil }) { store.lastError = nil }
        _ = save()
        publish()
    }

    /// Not before `date`, because the iPhone may take over the reading at once.
    func holdDelivery(_ id: String, until date: Date) { store.deliveries[id]?.retryAt = date }

    /// Nil when it was not sent.
    func sentDestination(of id: String) -> String? {
        store.deliveries[id].flatMap { $0.uploadedAt == nil ? nil : DirectWatchUploadDestination.name($0.baseURL, $0.username, $0.serialNumber) }
    }

    func readingStatus(forId id: String) -> DirectWatchServiceReadingStatus {
        guard let delivery = store.deliveries[id] else { return isReady ? .notTracked : .disabled }
        if delivery.uploadedAt != nil { return .uploaded }
        if delivery.authenticationBlocked || delivery.error != nil { return .error }
        return .pending
    }

    var statusPayload: [String: Any] { uploadStatus?.payload ?? [:] }

    func retryPendingUploads() {
        uploadNextReading()
        if !isUploading { scheduleRetry() }
    }

    // MARK: - Delivery

    /// Like the iPhone, which only sends the last eight hours. The iPhone still gets the older ones.
    private func dropOldAutomaticDeliveries() {
        let earliest = Date(timeIntervalSinceNow: -Self.lookback)
        let old = store.deliveries.filter { $0.value.isAutomatic == true && $0.value.uploadedAt == nil && $0.value.payload.date < earliest }
        guard !old.isEmpty else { return }
        giveBack(Set(old.keys))
    }

    private func uploadNextReading() {
        guard !isUploading else { return }
        dropOldAutomaticDeliveries()
        guard pause.isOver(), let configuration = store.configuration, configuration.enabled,
              configuration.revision != store.credentialSaveFailedForRevision,
              configuration.scheduleIsOn(at: .now), let delivery = nextDelivery(configuration: configuration) else { return }
        guard let credentials = loadCredentials(baseURL: delivery.baseURL, username: delivery.username) else {
            fail(delivery, "Dexcom Share credentials unavailable", authentication: true)
            return
        }
        isUploading = true
        let revision = configuration.revision
        Task { [weak self] in
            await self?.upload(delivery, credentials: credentials, revision: revision)
        }
    }

    private func upload(_ delivery: Delivery, credentials: DirectWatchDexcomShareCredentials, revision: Double) async {
        do {
            var sessionID = try await authenticate(delivery, credentials: credentials, revision: revision)
            var renewedSession = false
            var restartedMonitoring = false
            while true {
                do {
                    try await post(delivery, sessionID: sessionID, revision: revision)
                    break
                } catch let error as ShareError where error.code == "DuplicateEgvPosted" {
                    // Share already has this reading. Clear the queued retry.
                    diagnose("Server reported duplicate: measuredAt=\(delivery.payload.date.ISO8601Format())")
                    break
                } catch let error as ShareError where ["SessionNotValid", "SessionIdNotFound"].contains(error.code) && !renewedSession {
                    renewedSession = true
                    diagnose("Renewing expired Share session")
                    sessionID = try await authenticate(delivery, credentials: credentials, revision: revision, force: true)
                } catch let error as ShareError where error.code == "MonitoringSessionNotActive" && !restartedMonitoring {
                    restartedMonitoring = true
                    diagnose("Restarting remote monitoring")
                    try await startMonitoring(delivery, sessionID: sessionID, revision: revision)
                }
            }
            // Save the accepted result for this reading even if settings changed while the POST was in flight.
            complete(delivery, error: nil, authentication: false)
        } catch {
            if error is CancellationError || store.configuration?.revision != revision {
                isUploading = false
                publish()
                uploadNextReading()
                return
            }
            let authentication = (error as? ShareError).map {
                ["SSO_AuthenticateAccountNotFound", "SSO_AuthenticatePasswordInvalid"].contains($0.code)
            } ?? false
            complete(delivery, error: Self.diagnosticCode(error), authentication: authentication)
        }
    }

    /// Recheck collection, schedule and settings before each request. Any of them can change during login.
    private func requireCurrentConfiguration(_ revision: Double, delivery: Delivery) throws {
        // An automatic reading can be given back or dropped while its request is prepared.
        guard let configuration = store.configuration, configuration.enabled, configuration.revision == revision,
              delivery.isAutomatic != true || store.deliveries[delivery.payload.sampleID] != nil,
              mayDeliver(delivery.payload.sampleID, configuration: configuration),
              revision != store.credentialSaveFailedForRevision, configuration.scheduleIsOn(at: .now) else {
            throw CancellationError()
        }
    }

    private func authenticate(_ delivery: Delivery, credentials: DirectWatchDexcomShareCredentials,
                              revision: Double, force: Bool = false) async throws -> String {
        try requireCurrentConfiguration(revision, delivery: delivery)
        let account = Account(baseURL: delivery.baseURL, username: delivery.username)
        // The next queued reading may belong to a different account or region.
        if !force, let session, session.account == account { return session.id }
        if force { session = nil }
        let accountData = try await request(delivery, revision: revision, path: ConstantsDexcomShare.dexcomShareFollowAuthPath,
            body: ["accountName": credentials.username, "password": credentials.password,
                   "applicationId": ConstantsDexcomShare.applicationId], authentication: true)
        let accountID = try decodeIdentifier(accountData)
        let loginData = try await request(delivery, revision: revision, path: ConstantsDexcomShare.dexcomShareFollowLoginPath,
            body: ["accountId": accountID, "password": credentials.password,
                   "applicationId": ConstantsDexcomShare.applicationId], authentication: true)
        let newSession = try decodeIdentifier(loginData)
        try requireCurrentConfiguration(revision, delivery: delivery)
        session = (account, newSession)
        return newSession
    }

    private func startMonitoring(_ delivery: Delivery, sessionID: String, revision: Double) async throws {
        _ = try await request(delivery, revision: revision, path: ConstantsDexcomShare.dexcomShareUploadStartRemoteMonitoringSessionPath,
            query: [URLQueryItem(name: "sessionId", value: sessionID),
                    URLQueryItem(name: "serialNumber", value: delivery.serialNumber)])
    }

    private func post(_ delivery: Delivery, sessionID: String, revision: Double) async throws {
        let body: [String: Any] = ["Egvs": [delivery.payload.dictionary], "SN": delivery.serialNumber, "TA": -5]
        _ = try await request(delivery, revision: revision, path: ConstantsDexcomShare.dexcomShareUploadPostReceiverEgvRecordsPath,
            body: body, query: [URLQueryItem(name: "sessionId", value: sessionID)])
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            let answer = try await sendRequest(request)
            pause.requestEnded(hasAnswer: !DirectWatchUploadPause.isOutage(answer))
            return answer
        } catch {
            pause.requestEnded(hasAnswer: false)
            throw error
        }
    }

    private func request(_ delivery: Delivery, revision: Double, path: String, body: [String: Any]? = nil,
                         query: [URLQueryItem] = [], authentication: Bool = false) async throws -> Data {
        try requireCurrentConfiguration(revision, delivery: delivery)
        guard let base = URL(string: delivery.baseURL),
              let url = URLComponents(url: base.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), resolvingAgainstBaseURL: false)?.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ShareError(code: "InvalidURL")
        }
        components.queryItems = query.isEmpty ? nil : query
        guard let requestURL = components.url else { throw ShareError(code: "InvalidURL") }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(authentication
            ? "Dexcom%20Share/3.0.2.11 CFNetwork/1390 Darwin/22.0.0"
            : "Dexcom Share/3.0.2.11 CFNetwork/711.2.23 Darwin/14.0.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let measuredAt = delivery.payload.date.ISO8601Format()
        let startedAt = Date()
        diagnose("POST \(path) started: measuredAt=\(measuredAt)")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await send(request)
        } catch {
            diagnose("POST \(path) failed: measuredAt=\(measuredAt), error=\(Self.diagnosticCode(error))")
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw ShareError(code: "InvalidResponse") }
        diagnose("POST \(path) finished: measuredAt=\(measuredAt), HTTP=\(http.statusCode), elapsedMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))")
        guard (200...299).contains(http.statusCode) else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw ShareError(code: json?["Code"] as? String ?? "HTTP \(http.statusCode)", status: http.statusCode)
        }
        return data
    }

    private func decodeIdentifier(_ data: Data) throws -> String {
        guard let value = try? JSONDecoder().decode(String.self, from: data),
              UUID(uuidString: value) != nil, value != ConstantsDexcomShare.failedSessionId else {
            throw ShareError(code: "InvalidLoginResponse")
        }
        return value
    }

    private func nextDelivery(configuration: DirectWatchDexcomShareConfiguration) -> Delivery? {
        let pending = store.deliveries.values.filter {
            $0.awaitingReadingCommit != true && $0.uploadedAt == nil && !$0.authenticationBlocked
                && mayDeliver($0.payload.sampleID, configuration: configuration)
        }
        func isEarlier(_ delivery: Delivery) -> Bool { delivery.baseURL != configuration.baseURL || delivery.username != configuration.username }
        // After a failure at an earlier account, the current one goes first. Otherwise the earlier one would hold it up while it is down.
        let hasEarlierFailed = pending.contains { isEarlier($0) && $0.error != nil }
        func waits(_ delivery: Delivery) -> Int { hasEarlierFailed && isEarlier(delivery) ? 1 : 0 }
        return pending.filter { DirectWatchUploadRetry.isDue($0.retryAt, at: .now) }.min { (waits($0), $0.payload.date) < (waits($1), $1.payload.date) }
    }

    private func fail(_ delivery: Delivery, _ message: String, authentication: Bool) {
        guard var current = store.deliveries[delivery.payload.sampleID] else { return }
        current.failures += 1
        current.error = message
        current.authenticationBlocked = authentication
        // Without a network, it must not wait longer than the uploader itself.
        let longestDelay = pause.until == nil ? DirectWatchUploadRetry.maximumDelay : DirectWatchUploadPause.longest
        let delay = min(longestDelay, DirectWatchUploadRetry.delay(afterFailures: current.failures))
        current.retryAt = authentication ? nil : Date().addingTimeInterval(delay)
        store.deliveries[delivery.payload.sampleID] = current
        store.lastError = message
        _ = save()
        let retry = current.retryAt?.ISO8601Format() ?? "blocked pending settings change"
        diagnose("Delivery failed: measuredAt=\(delivery.payload.date.ISO8601Format()), retryAt=\(retry), error=\(message)")
        publish()
    }

    private func complete(_ delivery: Delivery, error: String?, authentication: Bool) {
        isUploading = false
        if let error {
            fail(delivery, error, authentication: authentication)
        } else {
            if var current = store.deliveries[delivery.payload.sampleID] {
                current.uploadedAt = .now
                current.error = nil
                current.authenticationBlocked = false
                current.retryAt = nil
                store.deliveries[delivery.payload.sampleID] = current
                store.lastError = nil
                trimDeliveredHistory()
                _ = save()
            }
            diagnose("Delivery accepted: measuredAt=\(delivery.payload.date.ISO8601Format())")
        }
        publish()
        uploadNextReading()
    }

    // MARK: - Status and retries

    private func publish() {
        let ready = hasUsableConfiguration
        let pending = store.deliveries.values.filter { $0.awaitingReadingCommit != true && $0.uploadedAt == nil }.count
        let failed = store.lastError != nil || store.deliveries.values.contains { $0.uploadedAt == nil && $0.error != nil }
        uploadStatus = DirectWatchUploadServiceStatus(service: .dexcomShare, isReady: ready,
            pending: pending, hasError: failed, lastUpload: store.deliveries.values.compactMap(\.uploadedAt).max())
        scheduleRetry()
        onStatusChange?()
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = nil
        guard !isUploading, let configuration = store.configuration, configuration.enabled,
              configuration.revision != store.credentialSaveFailedForRevision,
              let next = store.deliveries.values.filter({
                  $0.awaitingReadingCommit != true && $0.uploadedAt == nil && !$0.authenticationBlocked
                      && mayDeliver($0.payload.sampleID, configuration: configuration)
              })
                .min(by: { ($0.retryAt ?? .distantPast) < ($1.retryAt ?? .distantPast) }) else { return }
        let retryDelay = max(1, max(next.retryAt ?? .now, pause.until ?? .now).timeIntervalSinceNow)
        let delay = configuration.scheduleIsOn(at: .now) ? min(retryDelay, DirectWatchUploadRetry.maximumDelay)
            : DirectWatchUploadRetry.scheduleCheckInterval
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.uploadNextReading()
            if !self.isUploading { self.scheduleRetry() }
        }
    }

    // MARK: - Storage

    @discardableResult private func save() -> Bool {
        do {
            try DirectWatchSettings.writeJSONAtomically(store, to: storeURL)
            return true
        } catch {
            store.lastError = "Dexcom Share upload state could not be saved"
            diagnose("Upload state could not be saved: errorCode=\((error as NSError).code)")
            return false
        }
    }

    private func trimDeliveredHistory() {
        let sent = store.deliveries.filter { $0.value.uploadedAt != nil }
            .sorted { ($0.value.uploadedAt ?? .distantPast) > ($1.value.uploadedAt ?? .distantPast) }
        for (id, _) in sent.dropFirst(Self.maximumPendingReadings) { store.deliveries.removeValue(forKey: id) }
    }

    // MARK: - Keychain

    private func saveCredentials(_ credentials: DirectWatchDexcomShareCredentials, baseURL: String, username: String) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        let account = Self.keychainAccount(baseURL: baseURL, username: username)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.keychainService,
                                    kSecAttrAccount as String: account]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private func loadCredentials(baseURL: String, username: String) -> DirectWatchDexcomShareCredentials? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.keychainService,
                                    kSecAttrAccount as String: Self.keychainAccount(baseURL: baseURL, username: username),
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(DirectWatchDexcomShareCredentials.self, from: data)
    }

    private static func keychainAccount(baseURL: String, username: String) -> String {
        SHA256.hash(data: Data("\(baseURL)|\(username)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedBaseURL(_ value: String?) -> String? {
        guard let value, let url = URL(string: value), url.scheme == "https", url.host != nil else { return nil }
        return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: - Diagnostics

    private static func diagnosticCode(_ error: Error) -> String {
        if let error = error as? ShareError {
            let known = ["DuplicateEgvPosted", "SessionNotValid", "SessionIdNotFound", "MonitoringSessionNotActive",
                         "MonitoredReceiverSerialNumberDoesNotMatch", "MonitoredReceiverNotAssigned",
                         "SSO_AuthenticateAccountNotFound", "SSO_AuthenticatePasswordInvalid"]
            return known.contains(error.code) ? (error.status.map { "HTTP \($0) " } ?? "") + error.code
                : error.status.map { "HTTP \($0)" } ?? "Unrecognized Dexcom error"
        }
        let error = error as NSError
        return "\(error.domain == NSURLErrorDomain ? "Network" : "NSError") code=\(error.code)"
    }

    private func diagnose(_ message: String) { onDiagnostic?(message) }
}
