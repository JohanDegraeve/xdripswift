//
//  DirectWatchNightscoutUploader.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 14/11/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CryptoKit
import Foundation
import Security

#if os(iOS)
@testable import xdrip
#endif

/// Uploads Watch-owned readings to Nightscout. The Watch keeps the queue and retries locally.
/// The iPhone gets the ownership flag with each reading and a summary in the normal Watch status message.
@MainActor final class DirectWatchNightscoutUploader {
    // MARK: - Properties

    private static let configurationKey = DirectWatchUploadSettings.nightscoutConfigurationKey
    private static let credentialsKey = DirectWatchUploadSettings.nightscoutCredentialsKey
    private static let keychainService = "xdrip.directWatch.nightscout"
    private static let maxPendingReadings = 2016
    private static let maxRetainedDeliveredReadings = 2016
    private static let retryDelays: [TimeInterval] = [30, 60, 120, 300, 900]

    var isReady: Bool { uploadStatus?.isReady == true }
    var pendingCount: Int { uploadStatus?.pending ?? 0 }
    var onStatusChange: (() -> Void)?
    private var uploadStatus: DirectWatchUploadServiceStatus?
    var onDiagnostic: ((String) -> Void)?
    var collectionAllowsUpload: () -> Bool = { true }
    var returnedGrantReadingIDs: (DirectWatchPolicyControls.Grant.ID, Double) -> Set<String>? = { _, _ in nil }
    var isConfiguredToUpload: Bool { store.configuration?.enabled == true }
    var configurationRevision: Double { store.configuration?.revision ?? 0 }
    var scheduleIsActive: Bool { store.configuration?.scheduleIsOn(at: .now) ?? false }
    private var hasUsableConfiguration: Bool {
        guard let configuration = store.configuration, configuration.enabled,
              configuration.revision != store.credentialSaveFailedForRevision,
              let destination = configuration.destination,
              loadCredentials(destination: destination) != nil else { return false }
        return true
    }
    var canAcceptNewReading: Bool { pendingCount < Self.maxPendingReadings }

    func isReady(forRevision revision: Double) -> Bool {
        store.configuration?.revision == revision && hasUsableConfiguration
    }

    func shouldOwnNewReading(collectedAt: Date, phoneReachable: Bool, phoneSyncDisabled: Bool) -> Bool {
        guard (!phoneReachable || phoneSyncDisabled), let configuration = store.configuration,
              configuration.returnedGrantID == nil else { return false }
        return DirectWatchUploadRouting.shouldOwnReading(enabled: configuration.enabled,
            configurationReady: hasUsableConfiguration, queueHasCapacity: canAcceptNewReading,
            collectedAt: collectedAt, enabledSince: configuration.enabledSince)
    }

    private struct Payload: Codable, Equatable, Sendable {
        let sampleID: String
        let date: Date
        let value: Int
        let direction: String
        let device: String

        var dictionary: [String: Any] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let stamp = formatter.string(from: date)
            return ["_id": DirectWatchNightscoutUploader.stableNightscoutID(sampleID), "date": Int64((date.timeIntervalSince1970 * 1000).rounded()),
                    "dateString": stamp, "sysTime": stamp, "type": "sgv", "sgv": value,
                    "direction": direction, "device": device]
        }
    }

    private struct Delivery: Codable, Equatable, Sendable {
        let payload: Payload
        let destination: String
        /// Of an automatic handoff. The iPhone uploads it when the destination changes, so it never goes to the old one.
        var isAutomatic: Bool?
        var awaitingReadingCommit: Bool?
        var attempted: Bool?
        var failures = 0
        var retryAt: Date?
        var uploadedAt: Date?
        var authenticationBlocked = false
        var error: String?
    }

    private struct Store: Codable, Equatable, Sendable {
        var configuration: DirectWatchNightscoutConfiguration?
        var credentialSaveFailedForRevision: Double? = nil
        var deliveries: [String: Delivery] = [:]
        var lastError: String?
    }
    private enum ReadBackResult: Equatable { case found, absent, uncertain }

    private let storeURL: URL
    private let sendRequest: @MainActor (URLRequest) async throws -> (Data, URLResponse)
    private var store = Store()
    private var storageReadFailed = false
    private(set) var isUploading = false
    private var retryTask: Task<Void, Never>?
    private var pause = DirectWatchUploadPause()

    // MARK: - Initialization

    init(directory: URL? = nil, send: @escaping @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }) {
        self.sendRequest = send
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        storeURL = base.appendingPathComponent("DirectWatchNightscoutOutbox.json")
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
            store.lastError = "Saved Nightscout upload queue could not be read"
        }
    }

    // MARK: - Configuration and queue

    func hasOtherDestination(than payload: [String: Any]) -> Bool {
        guard let current = store.configuration, current.enabled, let next = Self.configuration(in: payload) else { return false }
        return current.destination != next.destination
    }

    static func configuration(in payload: [String: Any]) -> DirectWatchNightscoutConfiguration? {
        guard let data = payload[Self.configurationKey] as? Data, data.count <= 4096,
              let next = try? JSONDecoder().decode(DirectWatchNightscoutConfiguration.self, from: data),
              next.version == DirectWatchNightscoutConfiguration.version,
              next.revision.isFinite, next.revision > 0,
              next.destination == nil || DirectWatchNightscoutConfiguration.normalizedDestination(next.destination) == next.destination else { return nil }
        return next
    }

    @discardableResult
    func receiveConfiguration(_ payload: [String: Any], requirePersistence: Bool = false) -> Bool {
        guard let next = Self.configuration(in: payload) else { return false }
        return receiveConfiguration(next, from: payload, requirePersistence: requirePersistence)
    }

    /// Store credentials in Keychain by destination so retries can use the server chosen at collection time.
    func receiveConfiguration(
        _ next: DirectWatchNightscoutConfiguration, from payload: [String: Any], requirePersistence: Bool
    ) -> Bool {
        guard !storageReadFailed else { return false }
        if let current = store.configuration, next.revision < current.revision { return false }

        let credentials = (payload[Self.credentialsKey] as? Data).flatMap { data -> DirectWatchNightscoutCredentials? in
            guard data.count <= 4096 else { return nil }
            return try? JSONDecoder().decode(DirectWatchNightscoutCredentials.self, from: data)
        }
        let previous = store.configuration
        let returnedCredentialsMissing = next.enabled && next.returnedGrantID != nil
            && credentials.map(Self.hasUsableCredentials) != true
        let credentialsChanged = next.enabled && next.destination.flatMap { loadCredentials(destination: $0) } != credentials
        let hadCredentialSaveFailure = store.credentialSaveFailedForRevision != nil
        guard previous != next || credentialsChanged || hadCredentialSaveFailure || returnedCredentialsMissing else {
            let saved = !requirePersistence || save()
            uploadNextReading()
            return saved
        }
        if next.enabled {
            guard let destination = next.destination, let credentials, !returnedCredentialsMissing,
                  !credentialsChanged || saveCredentials(credentials, destination: destination) else {
                store.credentialSaveFailedForRevision = next.revision
                store.configuration = next
                dropAutomaticDeliveriesToOtherDestinations()
                store.lastError = "Nightscout credentials could not be saved"
                diagnose("Configuration not ready: credentials missing or Keychain write failed")
                save()
                publish()
                return false
            }
        }
        if hadCredentialSaveFailure { store.lastError = nil }
        store.credentialSaveFailedForRevision = nil
        store.configuration = next
        dropAutomaticDeliveriesToOtherDestinations()
        diagnose("Configuration applied: enabled=\(next.enabled), scheduleActive=\(scheduleIsActive), pending=\(pendingCount)")
        if credentialsChanged || hadCredentialSaveFailure || previous?.enabled != next.enabled || previous?.destination != next.destination {
            for id in store.deliveries.keys where store.deliveries[id]?.destination == next.destination {
                store.deliveries[id]?.authenticationBlocked = false
                store.deliveries[id]?.retryAt = nil
            }
        }
        let saved = save()
        pause.allowAttempt()
        publish()
        uploadNextReading()
        return saved
    }

    /// Also the ones that were sent, because the new destination doesn't have them.
    private func dropAutomaticDeliveriesToOtherDestinations() {
        guard let destination = store.configuration?.destination else { return }
        store.deliveries = store.deliveries.filter { $0.value.isAutomatic != true || $0.value.destination == destination }
    }

    /// False when it was given back or dropped, or uploads were turned off, while its request was prepared or running.
    private func isStillWanted(_ delivery: Delivery) -> Bool {
        delivery.isAutomatic != true
            || (store.configuration?.enabled == true && store.deliveries[delivery.payload.sampleID]?.destination == delivery.destination)
    }

    func stageReading(_ reading: DirectWatchBgReading, previous: () -> DirectWatchBgReading?) -> Bool {
        stageReading(id: reading.id, timeStamp: reading.timeStamp, mgDl: reading.effectiveGlucoseInMgDl, isAutomatic: reading.isAutomatic) {
            previous().map { ($0.timeStamp, $0.effectiveGlucoseInMgDl) }
        }
    }

    /// Save the pending upload before the collector marks the reading as Watch-owned.
    /// Wait for the collector to save the reading before sending it.
    func stageReading(id: String, timeStamp: Date, mgDl: Double, isAutomatic: Bool? = nil,
                      previous: () -> (timeStamp: Date, mgDl: Double)?) -> Bool {
        guard let value = Int(exactly: mgDl.rounded()), let configuration = store.configuration, configuration.enabled,
              let destination = configuration.destination, store.deliveries[id] == nil else { return false }
        guard canAcceptNewReading else {
            store.lastError = "Nightscout upload queue is full"
            publish()
            return false
        }
        let previousReading = previous()
        let minutes = previousReading.map { timeStamp.timeIntervalSince($0.timeStamp) / 60 }
        let direction = Self.direction(current: mgDl, previous: previousReading?.mgDl, minutes: minutes)
        let payload = Payload(sampleID: id, date: timeStamp, value: value, direction: direction, device: "xDrip4iOS Direct to Watch")
        store.deliveries[id] = Delivery(payload: payload, destination: destination, isAutomatic: isAutomatic, awaitingReadingCommit: true, attempted: false)
        guard save() else {
            store.deliveries.removeValue(forKey: id)
            diagnose("Queue save failed: measuredAt=\(timeStamp.ISO8601Format())")
            publish()
            return false
        }
        pause.allowAttempt()
        return true
    }

    /// If the app stops between the two saves, keep only uploads whose ownership was saved by the collector.
    func reconcileStagedReadings(committedIDs: Set<String>) {
        let stagedIDs = store.deliveries.values.filter { $0.awaitingReadingCommit == true }.map(\.payload.sampleID)
        guard !stagedIDs.isEmpty else { return }
        for id in stagedIDs {
            if committedIDs.contains(id) {
                store.deliveries[id]?.awaitingReadingCommit = nil
            } else {
                store.deliveries.removeValue(forKey: id)
            }
        }
        save()
        publish()
    }

    func retryPendingUploads() {
        uploadNextReading()
        if !isUploading { scheduleRetry() }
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

    /// Readings that wait since before a change of the interval can be too close together now. The iPhone still gets all of them.
    func spaceAutomaticDeliveries(minutesApart: Double) {
        var taken = store.deliveries.values.filter { $0.uploadedAt != nil }.map(\.payload.date)
        var tooClose = Set<String>()
        for payload in store.deliveries.values.filter({ $0.isAutomatic == true && $0.uploadedAt == nil }).map(\.payload).sorted(by: { $0.date < $1.date }) {
            if taken.contains(where: { abs($0.timeIntervalSince(payload.date)) < minutesApart * 60 }) {
                tooClose.insert(payload.sampleID)
            } else {
                taken.append(payload.date)
            }
        }
        giveBack(tooClose)
    }

    /// Not before `date`, because the iPhone may take over the reading at once.
    func holdDelivery(_ id: String, until date: Date) { store.deliveries[id]?.retryAt = date }

    /// Nil when it was not sent.
    func sentDestination(of id: String) -> String? {
        store.deliveries[id].flatMap { $0.uploadedAt == nil ? nil : DirectWatchUploadDestination.name($0.destination) }
    }

    func readingStatus(forId id: String) -> DirectWatchServiceReadingStatus {
        guard let delivery = store.deliveries[id] else { return isReady ? .notTracked : .disabled }
        if delivery.uploadedAt != nil { return .uploaded }
        if delivery.authenticationBlocked || delivery.error != nil { return .error }
        return .pending
    }

    var statusPayload: [String: Any] { uploadStatus?.payload ?? [:] }

    // MARK: - Delivery

    private func uploadFilter(for returnedGrantID: DirectWatchPolicyControls.Grant.ID?) -> ((String) -> Bool)? {
        guard let configuration = store.configuration, configuration.returnedGrantID == returnedGrantID else { return nil }
        guard let returnedGrantID else { return collectionAllowsUpload() ? { _ in true } : nil }
        guard configuration.revision != store.credentialSaveFailedForRevision,
              let readingIDs = returnedGrantReadingIDs(returnedGrantID, configuration.revision) else { return nil }
        return readingIDs.contains
    }

    private func uploadNextReading() {
        guard !isUploading, pause.isOver(), let configuration = store.configuration, configuration.enabled,
              configuration.scheduleIsOn(at: .now),
              let delivery = nextDelivery(at: .now, for: configuration.returnedGrantID) else { return }
        let canReadCredentials = delivery.destination != configuration.destination
            || configuration.revision != store.credentialSaveFailedForRevision
        let credentialRead = canReadCredentials ? readCredentials(destination: delivery.destination) : nil
        guard let credentials = credentialRead?.credentials,
              configuration.returnedGrantID == nil || Self.hasUsableCredentials(credentials) else {
            // After a restart, the Keychain may be unavailable until the first unlock.
            let shouldRetry = configuration.returnedGrantID != nil
                && (credentialRead?.status == errSecInteractionNotAllowed || credentialRead?.status == errSecNotAvailable)
            diagnose("Upload skipped: Watch credentials unavailable")
            setFailure(for: delivery.payload.sampleID, message: "Nightscout credentials unavailable", authentication: !shouldRetry)
            publish()
            return
        }
        guard let request = Self.request(destination: delivery.destination, credentials: credentials, method: "POST") else {
            diagnose("Upload skipped: Nightscout URL invalid")
            setFailure(for: delivery.payload.sampleID, message: "Nightscout URL is invalid", authentication: true)
            publish()
            return
        }

        isUploading = true
        var post = request
        post.httpBody = try? JSONSerialization.data(withJSONObject: [delivery.payload.dictionary])
        guard let body = post.httpBody, body.count < 48_000 else {
            isUploading = false
            diagnose("Upload skipped: invalid or oversized entry payload")
            setFailure(for: delivery.payload.sampleID, message: "Nightscout entry is too large", authentication: true)
            publish()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            guard self.isStillWanted(delivery) else {
                self.isUploading = false
                self.publish()
                self.uploadNextReading()
                return
            }
            guard self.uploadFilter(for: configuration.returnedGrantID)?(delivery.payload.sampleID) == true,
                  configuration.returnedGrantID == nil || (self.store.configuration?.enabled == true && self.scheduleIsActive
                      && self.loadCredentials(destination: delivery.destination) == credentials) else {
                self.isUploading = false
                self.publish()
                return
            }
            // A timeout or restart can hide a successful POST. Check for the entry before retrying.
            if delivery.attempted != false {
                switch await self.readBack(delivery, credentials: credentials) {
                case .found:
                    self.complete(delivery, accepted: true, failure: "", authenticationFailure: false)
                    return
                case .uncertain:
                    self.complete(delivery, accepted: false,
                        failure: "Could not verify whether Nightscout accepted this reading", authenticationFailure: false)
                    return
                case .absent: break
                }
            }
            // Settings can change while the readback is in flight.
            guard self.isStillWanted(delivery), self.uploadFilter(for: configuration.returnedGrantID)?(delivery.payload.sampleID) == true,
                  let current = self.store.configuration,
                  current.enabled, current.scheduleIsOn(at: .now),
                  self.loadCredentials(destination: delivery.destination) == credentials else {
                self.isUploading = false
                self.publish()
                return
            }
            // Save the attempt before posting so a restart still triggers verification.
            self.store.deliveries[delivery.payload.sampleID]?.attempted = true
            guard self.save() else {
                self.complete(delivery, accepted: false, failure: "Nightscout upload state could not be saved", authenticationFailure: false)
                return
            }
            self.diagnose("POST started: measuredAt=\(delivery.payload.date.ISO8601Format())")
            await self.perform(delivery: delivery, request: post, credentials: credentials)
        }
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            let answer = try await sendRequest(request)
            let isOutage = DirectWatchUploadPause.isOutage(answer)
            // While it accepts no entries, it can still answer questions about them.
            if isOutage || request.httpMethod == "POST" { pause.requestEnded(hasAnswer: !isOutage) }
            return answer
        } catch {
            pause.requestEnded(hasAnswer: false)
            throw error
        }
    }

    private func perform(delivery: Delivery, request: URLRequest,
                         credentials: DirectWatchNightscoutCredentials) async {
        var accepted = false
        var authenticationFailure = false
        var failure = "Nightscout did not confirm this reading"
        do {
            let (data, response) = try await send(request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if [401, 403].contains(http.statusCode) {
                authenticationFailure = true
                failure = "Nightscout rejected the credentials"
            } else if (200..<300).contains(http.statusCode) {
                let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
                accepted = Self.contains(delivery.payload, in: entries)
                if !accepted { accepted = await readBack(delivery, credentials: credentials) == .found }
            } else {
                failure = "Nightscout returned HTTP \(http.statusCode)"
                accepted = await readBack(delivery, credentials: credentials) == .found
            }
            diagnose("POST finished: measuredAt=\(delivery.payload.date.ISO8601Format()), HTTP=\(http.statusCode), accepted=\(accepted)")
        } catch {
            let transportError = "Network error \((error as NSError).code)"
            failure = transportError
            let readBackResult = await readBack(delivery, credentials: credentials)
            accepted = readBackResult == .found
            diagnose("POST result uncertain: measuredAt=\(delivery.payload.date.ISO8601Format()), readBack=\(readBackResult), error=\(transportError), accepted=\(accepted)")
        }

        complete(delivery, accepted: accepted, failure: failure,
                 authenticationFailure: authenticationFailure && loadCredentials(destination: delivery.destination) == credentials)
    }

    private func complete(_ delivery: Delivery, accepted: Bool, failure: String, authenticationFailure: Bool) {
        isUploading = false
        if accepted {
            if var current = store.deliveries[delivery.payload.sampleID], current.destination == delivery.destination {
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
        } else {
            setFailure(for: delivery.payload.sampleID, message: failure, authentication: authenticationFailure)
            let retry = store.deliveries[delivery.payload.sampleID]?.retryAt?.ISO8601Format() ?? "blocked pending settings change"
            diagnose("Delivery failed: measuredAt=\(delivery.payload.date.ISO8601Format()), retryAt=\(retry), error=\(failure)")
        }
        publish()
        uploadNextReading()
    }

    private func nextDelivery(at date: Date, for returnedGrantID: DirectWatchPolicyControls.Grant.ID?) -> Delivery? {
        let pending = pendingDeliveries(for: returnedGrantID)
        func isEarlier(_ delivery: Delivery) -> Bool { delivery.destination != store.configuration?.destination }
        // After a failure at an earlier address, the current one goes first. Otherwise the earlier one would hold it up while it is down.
        let hasEarlierFailed = pending.contains { isEarlier($0) && $0.error != nil }
        func waits(_ delivery: Delivery) -> Int { hasEarlierFailed && isEarlier(delivery) ? 1 : 0 }
        return pending.lazy.filter { DirectWatchUploadRetry.isDue($0.retryAt, at: date) }
            .min { (waits($0), $0.payload.date) < (waits($1), $1.payload.date) }
    }

    private func pendingDeliveries(for returnedGrantID: DirectWatchPolicyControls.Grant.ID?) -> [Delivery] {
        guard let includesReadingID = uploadFilter(for: returnedGrantID) else { return [] }
        return store.deliveries.values.filter {
            $0.awaitingReadingCommit != true && $0.uploadedAt == nil && !$0.authenticationBlocked
                && includesReadingID($0.payload.sampleID)
        }
    }

    private func readBack(_ delivery: Delivery, credentials: DirectWatchNightscoutCredentials) async -> ReadBackResult {
        // The address or the password can have changed since the request before this one.
        guard isStillWanted(delivery), delivery.isAutomatic != true
                || (collectionAllowsUpload() && loadCredentials(destination: delivery.destination) == credentials) else { return .uncertain }
        var result = ReadBackResult.uncertain
        defer { diagnose("GET verification: measuredAt=\(delivery.payload.date.ISO8601Format()), result=\(result)") }
        guard var request = Self.request(destination: delivery.destination, credentials: credentials, method: "GET"),
              let base = request.url,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return .uncertain }
        let millis = Int64((delivery.payload.date.timeIntervalSince1970 * 1000).rounded())
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "find[date][$gte]", value: String(millis - 1500)),
            URLQueryItem(name: "find[date][$lte]", value: String(millis + 1500)),
            URLQueryItem(name: "count", value: "100")]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        request.url = components.url
        do {
            let (data, response) = try await send(request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return .uncertain }
            result = Self.contains(delivery.payload, in: entries) ? .found : .absent
            return result
        } catch { return .uncertain }
    }

    private static func contains(_ payload: Payload, in entries: [[String: Any]]) -> Bool {
        entries.contains { entry in
            guard let date = entry["date"] as? NSNumber, let value = entry["sgv"] as? NSNumber else { return false }
            if entry["_id"] as? String == stableNightscoutID(payload.sampleID) {
                return entry["type"] as? String == "sgv" && value.intValue == payload.value
                    && abs(date.doubleValue - payload.date.timeIntervalSince1970 * 1000) <= 1
            }
            return abs(date.doubleValue - payload.date.timeIntervalSince1970 * 1000) <= 1
                && value.intValue == payload.value && entry["type"] as? String == "sgv"
                && entry["direction"] as? String == payload.direction
                && entry["device"] as? String == payload.device
        }
    }

    private static func request(destination: String, credentials: DirectWatchNightscoutCredentials,
                                method: String) -> URLRequest? {
        guard let base = URL(string: destination),
              var components = URLComponents(url: base.appendingPathComponent("api/v1/entries"), resolvingAgainstBaseURL: false) else { return nil }
        if let token = credentials.token, !token.isEmpty { components.queryItems = [URLQueryItem(name: "token", value: token)] }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.allowsCellularAccess = true
        }
        if let secret = credentials.secretHash, !secret.isEmpty { request.setValue(secret, forHTTPHeaderField: "api-secret") }
        return request
    }

    private func setFailure(for sampleID: String, message: String, authentication: Bool) {
        guard var delivery = store.deliveries[sampleID] else { return }
        let delays = Self.retryDelays
        delivery.failures = min(max(0, delivery.failures), delays.count - 1) + 1
        delivery.authenticationBlocked = authentication
        delivery.error = String(message.prefix(240))
        delivery.retryAt = authentication ? nil : .now.addingTimeInterval(delays[min(delivery.failures - 1, delays.count - 1)])
        store.deliveries[sampleID] = delivery
        store.lastError = delivery.error
        _ = save()
    }

    // MARK: - Status and retries

    private func publish() {
        let ready = hasUsableConfiguration
        let pending = store.deliveries.values.filter { $0.awaitingReadingCommit != true && $0.uploadedAt == nil }.count
        let destination = store.configuration?.destination
        let failed = store.lastError != nil || store.deliveries.values.contains { $0.uploadedAt == nil && $0.error != nil }
        let latestForDestination = store.deliveries.values.lazy
            .filter { $0.destination == destination }.compactMap(\.uploadedAt).max()
        uploadStatus = DirectWatchUploadServiceStatus(service: .nightscout, isReady: ready,
            pending: pending, hasError: failed, lastUpload: latestForDestination)
        scheduleRetry()
        onStatusChange?()
    }

    private func diagnose(_ message: String) { onDiagnostic?("Nightscout: \(message)") }

    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = nil
        guard !isUploading, let configuration = store.configuration, configuration.enabled,
              let next = pendingDeliveries(for: configuration.returnedGrantID)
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
            store.lastError = "Nightscout upload state could not be saved"
            diagnose("Upload state could not be saved: errorCode=\((error as NSError).code)")
            return false
        }
    }

    private func trimDeliveredHistory() {
        let successful = store.deliveries.filter { $0.value.uploadedAt != nil }
            .sorted { ($0.value.uploadedAt ?? .distantPast) > ($1.value.uploadedAt ?? .distantPast) }
        for (id, _) in successful.dropFirst(Self.maxRetainedDeliveredReadings) { store.deliveries.removeValue(forKey: id) }
    }

    // MARK: - Keychain

    private static func hasUsableCredentials(_ credentials: DirectWatchNightscoutCredentials) -> Bool {
        credentials.token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || credentials.secretHash.map { $0.count == 40 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } } == true
    }

    private func saveCredentials(_ credentials: DirectWatchNightscoutCredentials, destination: String) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.keychainService,
                                    kSecAttrAccount as String: destination]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private func loadCredentials(destination: String) -> DirectWatchNightscoutCredentials? {
        readCredentials(destination: destination).credentials
    }

    private func readCredentials(destination: String) -> (credentials: DirectWatchNightscoutCredentials?, status: OSStatus) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.keychainService,
                                    kSecAttrAccount as String: destination,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return (nil, status) }
        return (try? JSONDecoder().decode(DirectWatchNightscoutCredentials.self, from: data), status)
    }

    // MARK: - Payload

    private static func direction(current: Double, previous: Double?, minutes: Double?) -> String {
        guard let previous, let minutes, minutes > 0, minutes <= 10 else { return "NOT COMPUTABLE" }
        let slope = (current - previous) / minutes
        return DirectWatchGlucoseTrend.classify(slopeMgDlPerMinute: slope).direction
    }

    nonisolated private static func stableNightscoutID(_ sampleID: String) -> String {
        SHA256.hash(data: Data(sampleID.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
