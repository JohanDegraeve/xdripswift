//
//  DirectWatchOpenGluckUploader.swift
//  xDrip4iOS Watch app
//

import Foundation
import Security

#if os(iOS)
@testable import xdrip
#endif

/// Uploads Watch-owned readings to OpenGlück while the iPhone is away. The Watch keeps the queue and retries locally.
///
/// Uploading a record again replaces it, so unlike Nightscout an uncertain result is simply sent again.
/// The iPhone always uploads every reading it receives, including those the Watch already sent, because only
/// the iPhone has the post-processed values. The Watch stops handling a reading once the iPhone has saved it.
@MainActor final class DirectWatchOpenGluckUploader {
    struct Reading: Equatable {
        let id: String
        let timeStamp: Date
        let mgDl: Double
    }

    // MARK: - Properties

    private static let keychainService = "xdrip.directWatch.openGluck"
    private static let maxPendingReadings = 2016
    private static let maxRetainedDeliveredReadings = 2016
    private static let maxInstantRecordsPerRequest = 300
    private static let retryDelays: [TimeInterval] = [30, 60, 120, 300, 900]

    var isReady: Bool { uploadStatus?.isReady == true }
    var pendingCount: Int { uploadStatus?.pending ?? 0 }
    var isConfiguredToUpload: Bool { store.configuration?.enabled == true }
    var onStatusChange: (() -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var collectionAllowsUpload: () -> Bool = { true }
    /// Every reading on the Watch, including those the iPhone already has. The historic record of a slot
    /// can be a reading that was collected just before the iPhone went away.
    var collectedReadings: () -> [Reading] = { [] }
    private(set) var isUploading = false

    private var hasUsableConfiguration: Bool {
        guard let configuration = store.configuration, configuration.enabled,
              configuration.revision != store.credentialSaveFailedForRevision,
              let hostname = configuration.hostname else { return false }
        return readToken(hostname: hostname).token != nil
    }

    private struct Delivery: Codable, Equatable {
        let timeStamp: Date
        let mgDl: Double
        var awaitingReadingCommit: Bool?
        var uploadedAt: Date?
        /// The slot of this reading still needs its historic record.
        var awaitingHistoric = true
    }

    private struct Store: Codable, Equatable {
        var configuration: DirectWatchOpenGluckConfiguration?
        var credentialSaveFailedForRevision: Double?
        var deliveries: [String: Delivery] = [:]
        // One request carries all due readings, so failures belong to the queue and not to a reading.
        var failures = 0
        var retryAt: Date?
        var authenticationBlocked = false
        var lastError: String?
    }

    private struct GlucoseRecord: Encodable {
        let timestamp: Date
        let mgDl: Int
        let recordType: String

        enum CodingKeys: String, CodingKey {
            case timestamp, mgDl
            case recordType = "record_type"
        }
    }

    private struct InstantRecord: Encodable {
        let timestamp: Date
        let mgDl: Int
        let modelName: String
        let deviceID: String

        enum CodingKeys: String, CodingKey {
            case timestamp, mgDl
            case modelName = "model_name"
            case deviceID = "device_id"
        }
    }

    private struct GlucoseUpload: Encodable {
        struct Properties: Encodable {
            let hasRealTime: Bool
            let realTimeInterval: Int

            enum CodingKeys: String, CodingKey {
                case hasRealTime = "has-real-time"
                case realTimeInterval = "real-time-interval"
            }
        }

        struct Device: Encodable {
            let modelName: String
            let deviceID: String

            enum CodingKeys: String, CodingKey {
                case modelName = "model_name"
                case deviceID = "device_id"
            }
        }

        let properties: Properties
        let device: Device
        let records: [GlucoseRecord]

        enum CodingKeys: String, CodingKey {
            case properties = "current-cgm-device-properties"
            case device
            case records = "glucose-records"
        }
    }

    private struct InstantUpload: Encodable {
        let records: [InstantRecord]

        enum CodingKeys: String, CodingKey {
            case records = "instant-glucose-records"
        }
    }

    private struct LastRecords: Decodable {
        struct Low: Decodable {
            let timestamp: String
            let deleted: Bool
        }

        let lows: [Low]?

        enum CodingKeys: String, CodingKey { case lows = "low-records" }
    }

    private struct Batch {
        let path: String
        let body: Data
        let recordCount: Int
        /// Readings this request sends.
        let uploaded: Set<String>
        /// Readings whose slot has its historic record once this request succeeds.
        let settled: Set<String>
        /// Late readings that are neither the historic record of their slot nor recent enough to be a scan.
        let superseded: Set<String>
    }

    private let storeURL: URL
    private let sendRequest: @MainActor (URLRequest) async throws -> (Data, URLResponse)
    private let now: () -> Date
    private var store = Store()
    private var storageReadFailed = false
    private var uploadStatus: DirectWatchUploadServiceStatus?
    private var retryTask: Task<Void, Never>?
    /// Lows logged by the user, as last received from the server.
    private(set) var loggedLows: [Date] = []

    // MARK: - Initialization

    init(directory: URL? = nil, now: @escaping () -> Date = { Date() },
         send: @escaping @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
             try await URLSession.shared.data(for: $0)
         }) {
        self.now = now
        sendRequest = send
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        storeURL = base.appendingPathComponent("DirectWatchOpenGluckOutbox.json")
        do {
            store = try JSONDecoder().decode(Store.self, from: Data(contentsOf: storeURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch has no outbox yet.
        } catch {
            storageReadFailed = true
            store.lastError = "Saved OpenGlück upload queue could not be read"
        }
        publish()
    }

    // MARK: - Configuration

    static func configuration(in payload: [String: Any]) -> DirectWatchOpenGluckConfiguration? {
        guard let data = payload[DirectWatchUploadSettings.openGluckConfigurationKey] as? Data, data.count <= 4096,
              let next = try? JSONDecoder().decode(DirectWatchOpenGluckConfiguration.self, from: data),
              next.version == DirectWatchOpenGluckConfiguration.version,
              next.revision.isFinite, next.revision > 0,
              !next.enabled || (next.hostname?.isEmpty == false && !next.deviceID.isEmpty) else { return nil }
        return next
    }

    func isReady(forRevision revision: Double) -> Bool {
        store.configuration?.revision == revision && hasUsableConfiguration
    }

    func receiveConfiguration(_ payload: [String: Any]) {
        guard !storageReadFailed, let next = Self.configuration(in: payload) else { return }
        let previous = store.configuration
        if let previous, next.revision < previous.revision { return }

        let token = (payload[DirectWatchUploadSettings.openGluckCredentialsKey] as? Data).flatMap { data -> String? in
            guard data.count <= 4096 else { return nil }
            return (try? JSONDecoder().decode(DirectWatchOpenGluckCredentials.self, from: data))?.token
        }
        var tokenChanged = false
        if next.enabled, let hostname = next.hostname {
            tokenChanged = token == nil || readToken(hostname: hostname).token != token
            if tokenChanged {
                guard let token, !token.isEmpty, saveToken(token, hostname: hostname) else {
                    store.configuration = next
                    store.credentialSaveFailedForRevision = next.revision
                    store.lastError = "OpenGlück token could not be saved"
                    diagnose("Configuration not ready: token missing or Keychain write failed")
                    save()
                    publish()
                    return
                }
            }
        }
        if previous?.hostname != next.hostname || !next.enabled { loggedLows = [] }
        let hadCredentialSaveFailure = store.credentialSaveFailedForRevision != nil
        store.configuration = next
        store.credentialSaveFailedForRevision = nil
        if tokenChanged || hadCredentialSaveFailure || previous?.enabled != next.enabled || previous?.hostname != next.hostname {
            clearFailure()
            diagnose("Configuration applied: enabled=\(next.enabled), glucoseRecords=\(next.uploadsGlucoseRecords), pending=\(pendingCount)")
        }
        save()
        publish()
        uploadNextBatch()
    }

    // MARK: - Queue

    func shouldOwnNewReading(collectedAt: Date, phoneReachable: Bool, phoneSyncDisabled: Bool) -> Bool {
        guard !phoneReachable || phoneSyncDisabled, let configuration = store.configuration else { return false }
        return DirectWatchUploadRouting.shouldOwnReading(enabled: configuration.enabled,
            configurationReady: hasUsableConfiguration, queueHasCapacity: pendingCount < Self.maxPendingReadings,
            collectedAt: collectedAt, enabledSince: configuration.enabledSince)
    }

    /// Save the pending upload before the collector marks the reading as Watch-owned.
    /// Wait for the collector to save the reading before sending it.
    func stageReading(_ reading: DirectWatchBgReading) -> Bool {
        let mgDl = reading.effectiveGlucoseInMgDl
        guard mgDl.isFinite, isConfiguredToUpload, store.deliveries[reading.id] == nil else { return false }
        store.deliveries[reading.id] = Delivery(timeStamp: reading.timeStamp, mgDl: mgDl, awaitingReadingCommit: true)
        guard save() else {
            store.deliveries.removeValue(forKey: reading.id)
            publish()
            return false
        }
        return true
    }

    /// If the app stops between the two saves, keep only uploads whose ownership was saved by the collector.
    func reconcileStagedReadings(committedIDs: Set<String>) {
        let staged = store.deliveries.filter { $0.value.awaitingReadingCommit == true }.keys
        guard !staged.isEmpty else { return }
        for id in staged {
            if committedIDs.contains(id) {
                store.deliveries[id]?.awaitingReadingCommit = nil
                // The network may be back, so a new reading doesn't wait for the previous retry.
                store.retryAt = nil
            } else {
                store.deliveries.removeValue(forKey: id)
            }
        }
        save()
        publish()
    }

    /// The iPhone uploads the readings it saved. Sending them later from here would replace its
    /// post-processed values with those of the sensor.
    func phoneSavedReadings(_ ids: [String]) {
        let previous = store.deliveries
        for id in ids {
            guard let delivery = store.deliveries[id], delivery.awaitingReadingCommit != true else { continue }
            if delivery.uploadedAt == nil { store.deliveries.removeValue(forKey: id) }
            else { store.deliveries[id]?.awaitingHistoric = false }
        }
        guard store.deliveries != previous else { return }
        if !store.authenticationBlocked, !store.deliveries.values.contains(where: Self.isOpen) { clearFailure() }
        save()
        publish()
    }

    func retryPendingUploads() {
        uploadNextBatch()
        if !isUploading { scheduleRetry() }
    }

    func readingStatus(forId id: String) -> DirectWatchServiceReadingStatus {
        guard let delivery = store.deliveries[id] else { return isReady ? .notTracked : .disabled }
        if delivery.uploadedAt != nil { return .uploaded }
        return store.lastError == nil ? .pending : .error
    }

    var statusPayload: [String: Any] { uploadStatus?.payload ?? [:] }

    // MARK: - Delivery

    private static func isOpen(_ delivery: Delivery) -> Bool {
        delivery.awaitingReadingCommit != true && (delivery.uploadedAt == nil || delivery.awaitingHistoric)
    }

    private func nextBatch(at now: Date) -> Batch? {
        guard let configuration = store.configuration, configuration.enabled, collectionAllowsUpload() else { return nil }
        let open = store.deliveries.filter { Self.isOpen($0.value) }
        guard !open.isEmpty else { return nil }
        return configuration.uploadsGlucoseRecords ? glucoseBatch(open, configuration: configuration, now: now)
            : instantBatch(open, configuration: configuration)
    }

    private func instantBatch(_ open: [String: Delivery], configuration: DirectWatchOpenGluckConfiguration) -> Batch? {
        let due = open.filter { $0.value.uploadedAt == nil }.sorted { $0.value.timeStamp < $1.value.timeStamp }
            .prefix(Self.maxInstantRecordsPerRequest)
        guard !due.isEmpty else { return nil }
        let records = due.map {
            InstantRecord(timestamp: $0.value.timeStamp, mgDl: Int($0.value.mgDl.rounded()),
                          modelName: OpenGluckRecordSelection.modelName, deviceID: configuration.deviceID)
        }
        guard let body = try? Self.encoder.encode(InstantUpload(records: records)) else { return nil }
        let ids = Set(due.map(\.key))
        return Batch(path: "/opengluck/instant-glucose/upload", body: body, recordCount: records.count,
                     uploaded: ids, settled: ids, superseded: [])
    }

    private func glucoseBatch(_ open: [String: Delivery], configuration: DirectWatchOpenGluckConfiguration, now: Date) -> Batch? {
        guard let start = open.values.map(\.timeStamp).min().map(OpenGluckRecordSelection.slotStart) else { return nil }
        var readings = collectedReadings().filter { $0.timeStamp >= start }
        let known = Set(readings.map(\.id))
        readings += open.filter { !known.contains($0.key) }.map { Reading(id: $0.key, timeStamp: $0.value.timeStamp, mgDl: $0.value.mgDl) }

        let selection = OpenGluckRecordSelection.split(readings, now: now, timeStamp: \.timeStamp)
        let openSlots = Set(open.values.lazy.filter(\.awaitingHistoric).map { OpenGluckRecordSelection.slotStart(of: $0.timeStamp) })
        let historics = selection.historics.filter {
            openSlots.contains(OpenGluckRecordSelection.slotStart(of: $0.timeStamp))
                // already sent, or left to the iPhone
                && store.deliveries[$0.id]?.awaitingHistoric != false
        }
        // The iPhone already sent the scans that are not in the queue.
        let scans = selection.scans.filter { open[$0.id].map { $0.uploadedAt == nil } == true }

        let uploaded = Set((historics + scans).map(\.id)).intersection(open.keys)
        let historicSlots = Set(historics.map { OpenGluckRecordSelection.slotStart(of: $0.timeStamp) })
        // Recent readings that will be historic records themselves must stay in the queue until then.
        let futureHistorics = Set(OpenGluckRecordSelection.split(readings, now: .distantFuture, timeStamp: \.timeStamp).historics
            .filter { now.timeIntervalSince($0.timeStamp) < OpenGluckRecordSelection.historicAge }.map(\.id))
        let settled = Set(open.lazy.filter { id, delivery in
            guard !futureHistorics.contains(id) else { return false }
            let slot = OpenGluckRecordSelection.slotStart(of: delivery.timeStamp)
            // A past slot has no historic record of its own when it only holds a near-duplicate.
            return historicSlots.contains(slot)
                || slot <= now.addingTimeInterval(-OpenGluckRecordSelection.historicAge - OpenGluckRecordSelection.slotDuration)
        }.map(\.key))
        let selectedScans = Set(selection.scans.map(\.id))
        let superseded = Set(open.lazy.filter { id, delivery in
            delivery.uploadedAt == nil && !uploaded.contains(id) && !selectedScans.contains(id)
        }.map(\.key))

        let records = historics.map { GlucoseRecord(timestamp: $0.timeStamp, mgDl: Int($0.mgDl.rounded()), recordType: "historic") }
            + scans.map { GlucoseRecord(timestamp: $0.timeStamp, mgDl: Int($0.mgDl.rounded()), recordType: "scan") }
        guard !records.isEmpty else {
            // Only near-duplicates are left, there is nothing to send for them.
            if !superseded.isEmpty {
                superseded.forEach { store.deliveries.removeValue(forKey: $0) }
                save()
            }
            return nil
        }
        let upload = GlucoseUpload(
            properties: .init(hasRealTime: true, realTimeInterval: OpenGluckRecordSelection.realTimeInterval),
            device: .init(modelName: OpenGluckRecordSelection.modelName, deviceID: configuration.deviceID), records: records)
        guard let body = try? Self.encoder.encode(upload) else { return nil }
        return Batch(path: "/opengluck/upload", body: body, recordCount: records.count,
                     uploaded: uploaded, settled: settled, superseded: superseded)
    }

    private func uploadNextBatch() {
        let now = now()
        guard !isUploading, !store.authenticationBlocked, store.retryAt.map({ $0 <= now }) ?? true,
              let configuration = store.configuration,
              configuration.revision != store.credentialSaveFailedForRevision,
              let hostname = configuration.hostname, let batch = nextBatch(at: now) else { return }
        let read = readToken(hostname: hostname)
        guard let token = read.token else {
            // After a restart, the Keychain may be unavailable until the first unlock.
            let locked = read.status == errSecInteractionNotAllowed || read.status == errSecNotAvailable
            fail("OpenGlück token unavailable", authentication: !locked)
            return
        }
        guard let url = URL(string: DirectWatchOpenGluckConfiguration.origin(for: hostname) + batch.path), url.host != nil else {
            fail("OpenGlück hostname is invalid", authentication: true)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = batch.body
        request.allowsCellularAccess = true
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        isUploading = true
        diagnose("POST started: records=\(batch.recordCount)")
        Task { [weak self] in await self?.send(request, batch: batch, configuration: configuration, token: token) }
    }

    private func send(_ request: URLRequest, batch: Batch, configuration: DirectWatchOpenGluckConfiguration, token: String) async {
        var failure: String?
        var authenticationFailure = false
        do {
            let (data, response) = try await sendRequest(request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if [401, 403].contains(code) {
                failure = "OpenGlück rejected the token"
                authenticationFailure = true
            } else if code != 200 {
                failure = "OpenGlück returned HTTP \(code)"
            } else if (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["success"] as? Bool == false {
                failure = "OpenGlück did not save the readings"
            }
        } catch {
            failure = "Network error \((error as NSError).code)"
        }
        isUploading = false

        // The result says nothing about a server or token that changed while the request was in flight.
        let isCurrent = store.configuration?.hostname == configuration.hostname
            && configuration.hostname.map { readToken(hostname: $0).token == token } == true
        guard isCurrent else {
            publish()
            uploadNextBatch()
            return
        }
        if let failure {
            fail(failure, authentication: authenticationFailure)
            return
        }
        for id in batch.uploaded where store.deliveries[id]?.uploadedAt == nil { store.deliveries[id]?.uploadedAt = now() }
        for id in batch.settled { store.deliveries[id]?.awaitingHistoric = false }
        for id in batch.superseded { store.deliveries.removeValue(forKey: id) }
        clearFailure()
        trimDeliveredHistory()
        diagnose("Delivery accepted: records=\(batch.recordCount)")
        let saved = save()
        publish()
        if saved { uploadNextBatch() }
    }

    private func fail(_ message: String, authentication: Bool) {
        store.failures = min(store.failures, Self.retryDelays.count - 1) + 1
        store.authenticationBlocked = authentication
        store.retryAt = authentication ? nil : now().addingTimeInterval(Self.retryDelays[store.failures - 1])
        store.lastError = message
        diagnose("Delivery failed: \(message), retryAt=\(store.retryAt?.ISO8601Format() ?? "blocked pending settings change")")
        save()
        publish()
    }

    private func clearFailure() {
        store.failures = 0
        store.retryAt = nil
        store.authenticationBlocked = false
        store.lastError = nil
    }

    // MARK: - Logged lows

    /// Asks the server for the lows the user logged.
    /// - returns: nil if there is no answer within the given time
    func fetchLoggedLows(timeout: TimeInterval) async -> [Date]? {
        guard let hostname = store.configuration?.hostname, let token = readToken(hostname: hostname).token,
              let url = URL(string: DirectWatchOpenGluckConfiguration.origin(for: hostname)
                + "/opengluck/last?last_n_glucose=1&max_duration=\(Int(OpenGluckLoggedLow.silencesFor * 2))") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.allowsCellularAccess = true
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let response = Task { try await sendRequest(request) }
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            response.cancel()
        }
        defer { deadline.cancel() }
        do {
            let (data, result) = try await response.value
            guard (result as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let lows = try (JSONDecoder().decode(LastRecords.self, from: data).lows ?? []).filter { !$0.deleted }.map { low in
                // same as the OpenGlück library, which ignores fractions of a second
                let timestamp = low.timestamp.replacingOccurrences(of: "\\.[0-9]+", with: "", options: .regularExpression)
                guard let date = ISO8601DateFormatter().date(from: timestamp) else { throw URLError(.cannotParseResponse) }
                return date
            }
            // The server can have changed in the meantime.
            guard store.configuration?.hostname == hostname else { return nil }
            loggedLows = lows
            return lows
        } catch {
            diagnose("Logged lows not received: \((error as NSError).domain)/\((error as NSError).code)")
            return nil
        }
    }

    // MARK: - Status and retries

    private func publish() {
        uploadStatus = DirectWatchUploadServiceStatus(service: .openGluck, isReady: hasUsableConfiguration,
            pending: store.deliveries.values.filter { $0.awaitingReadingCommit != true && $0.uploadedAt == nil }.count,
            hasError: store.lastError != nil, lastUpload: store.deliveries.values.compactMap(\.uploadedAt).max())
        scheduleRetry()
        onStatusChange?()
    }

    private func diagnose(_ message: String) { onDiagnostic?("OpenGlück: \(message)") }

    /// Only failures need a timer. Readings that become old enough to be historic are sent with the next reading.
    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = nil
        guard !isUploading, !store.authenticationBlocked, isConfiguredToUpload, collectionAllowsUpload(),
              let retryAt = store.retryAt, store.deliveries.values.contains(where: Self.isOpen) else { return }
        let delay = max(1, retryAt.timeIntervalSince(now()))
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            self?.retryPendingUploads()
        }
    }

    // MARK: - Storage

    @discardableResult private func save() -> Bool {
        do {
            try DirectWatchSettings.writeJSONAtomically(store, to: storeURL)
            return true
        } catch {
            store.lastError = "OpenGlück upload state could not be saved"
            diagnose("Upload state could not be saved: errorCode=\((error as NSError).code)")
            return false
        }
    }

    private func trimDeliveredHistory() {
        let delivered = store.deliveries.filter { $0.value.uploadedAt != nil && !$0.value.awaitingHistoric }
            .sorted { $0.value.timeStamp > $1.value.timeStamp }
        for (id, _) in delivered.dropFirst(Self.maxRetainedDeliveredReadings) { store.deliveries.removeValue(forKey: id) }
    }

    /// Same date format as the OpenGlück library: whole seconds, so timestamps match those sent by the iPhone.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    // MARK: - Keychain

    private static func keychainQuery(hostname: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
         kSecAttrAccount as String: hostname]
    }

    private func saveToken(_ token: String, hostname: String) -> Bool {
        let query = Self.keychainQuery(hostname: hostname)
        let data = Data(token.utf8)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private func readToken(hostname: String) -> (token: String?, status: OSStatus) {
        var query = Self.keychainQuery(hostname: hostname)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return (nil, status) }
        return (String(data: data, encoding: .utf8), status)
    }
}

/// Keeps the Watch silent for a low that the user already logged in OpenGlück.
///
/// watchOS can suspend the app before the server answers. The alert is therefore first scheduled a few seconds
/// ahead, and cancelled if the low turns out to be logged. Without an answer, watchOS presents it.
@MainActor final class DirectWatchLowAlertGate {
    static let timeout: TimeInterval = 5
    /// Longer than the timeout, so that an alert is never presented and then withdrawn.
    static let fallbackDelay: TimeInterval = 8

    private let now: () -> Date
    private var askedAt: Date?

    init(now: @escaping () -> Date = { Date() }) { self.now = now }

    /// - parameters:
    ///     - knownLows: lows received earlier, used when there is no answer
    ///     - ask: returns the logged lows, nil if there is no answer
    ///     - isStillWanted: checked after the answer, the iPhone can be back for example
    ///     - schedule: presents the alert after a delay, and replaces the one scheduled before
    ///     - cancel: cancels the alert if it is not presented yet
    func raise(measuredAt: Date, knownLows: [Date], ask: @escaping @MainActor () async -> [Date]?,
               isStillWanted: @escaping @MainActor () -> Bool,
               schedule: @escaping @MainActor (_ delay: TimeInterval) -> Void, cancel: @escaping @MainActor () -> Void) {
        let started = now()
        // An answer that never came because the app was suspended must not block the next alert.
        guard askedAt.map({ started.timeIntervalSince($0) >= Self.fallbackDelay }) ?? true else { return }
        askedAt = started
        let hasFallback = !OpenGluckLoggedLow.covers(measuredAt, in: knownLows)
        if hasFallback { schedule(Self.fallbackDelay) }
        Task {
            let lows = await ask() ?? knownLows
            guard askedAt == started else { return }
            askedAt = nil
            // watchOS already presented it
            if hasFallback, now().timeIntervalSince(started) >= Self.fallbackDelay { return }
            if isStillWanted(), !OpenGluckLoggedLow.covers(measuredAt, in: lows) { schedule(0) } else { cancel() }
        }
    }
}
