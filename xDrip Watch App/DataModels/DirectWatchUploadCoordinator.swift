//
//  DirectWatchUploadCoordinator.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 26/11/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Combine
import Foundation

#if os(iOS)
@testable import xdrip
#endif

/// Routes each Watch reading to the configured services and keeps their upload status separate.
@MainActor final class DirectWatchUploadCoordinator: ObservableObject {
    struct ReadingUploadRow: Identifiable {
        let service: DirectWatchUploadService
        let title: String
        let status: DirectWatchServiceReadingStatus
        var id: DirectWatchUploadService { service }
    }

    let nightscoutUploader: DirectWatchNightscoutUploader
    let dexcomShareUploader: DirectWatchDexcomShareUploader
    let openGluckUploader: DirectWatchOpenGluckUploader
    @Published private(set) var cloudUploadEnabled = false

    init(nightscoutUploader: DirectWatchNightscoutUploader? = nil,
         dexcomShareUploader: DirectWatchDexcomShareUploader? = nil,
         openGluckUploader: DirectWatchOpenGluckUploader? = nil) {
        let nightscoutUploader = nightscoutUploader ?? DirectWatchNightscoutUploader()
        let dexcomShareUploader = dexcomShareUploader ?? DirectWatchDexcomShareUploader()
        self.nightscoutUploader = nightscoutUploader
        self.dexcomShareUploader = dexcomShareUploader
        let openGluckUploader = openGluckUploader ?? DirectWatchOpenGluckUploader()
        self.openGluckUploader = openGluckUploader
        // Restore the switch so the Watch can resume uploads after a restart while the iPhone is away.
        cloudUploadEnabled = UserDefaults.standard.object(forKey: DirectWatchUploadSettings.enabledKey) as? Bool
            ?? (nightscoutUploader.isConfiguredToUpload || dexcomShareUploader.isConfiguredToUpload
                || openGluckUploader.isConfiguredToUpload)
        nightscoutUploader.onStatusChange = { [weak self] in self?.objectWillChange.send() }
        dexcomShareUploader.onStatusChange = { [weak self] in self?.objectWillChange.send() }
        openGluckUploader.onStatusChange = { [weak self] in self?.objectWillChange.send() }
    }

    var isUploading: Bool { nightscoutUploader.isUploading || dexcomShareUploader.isUploading || openGluckUploader.isUploading }
    var statusPayload: [String: Any] {
        [DirectWatchUploadSettings.statusKey: nightscoutUploader.statusPayload
            .merging(dexcomShareUploader.statusPayload, uniquingKeysWith: { _, new in new })
            .merging(openGluckUploader.statusPayload, uniquingKeysWith: { _, new in new })]
    }

    func setupRows(for services: [DirectWatchUploadService], collectionAllowsUpload: Bool, isPaused: Bool) -> [DirectWatchUploadRow] {
        guard cloudUploadEnabled else { return [] }
        return services.map { service in
            let provider: (title: String, ready: Bool, scheduleActive: Bool)
            switch service {
            case .nightscout:
                provider = (TextsDirectWatch.nightscoutUpload, nightscoutUploader.isReady, nightscoutUploader.scheduleIsActive)
            case .dexcomShare:
                provider = ("Dexcom", dexcomShareUploader.isReady, dexcomShareUploader.scheduleIsActive)
            case .openGluck:
                provider = ("OpenGlück", openGluckUploader.isReady, true)
            }
            let active = provider.ready && collectionAllowsUpload && provider.scheduleActive
            let paused = provider.ready && (isPaused || (collectionAllowsUpload && !provider.scheduleActive))
            return DirectWatchUploadRow(service: service, title: provider.title, status: active ? .enabled : paused ? .paused : .disabled)
        }
    }

    func readingUploadRows(for reading: DirectWatchBgReading) -> [ReadingUploadRow] {
        guard cloudUploadEnabled else { return [] }
        let candidates: [(ReadingUploadRow, Bool?)] = [
            (.init(service: .nightscout, title: TextsDirectWatch.nightscoutUpload,
                   status: nightscoutUploader.readingStatus(forId: reading.id)), reading.watchNightscoutOwned),
            (.init(service: .dexcomShare, title: TextsDirectWatch.dexcomShareUpload,
                   status: dexcomShareUploader.readingStatus(forId: reading.id)), reading.watchDexcomShareOwned),
            (.init(service: .openGluck, title: "OpenGlück",
                   status: openGluckUploader.readingStatus(forId: reading.id)), reading.watchOpenGluckOwned)
        ]
        return candidates.compactMap { row, watchOwned in
            switch row.status {
            case .pending, .uploaded, .error: return row
            case .disabled, .notTracked: return watchOwned == true ? row : nil
            }
        }
    }

    var returnedUploadSettingsRevision: Double {
        UserDefaults.standard.double(forKey: DirectWatchSettings.revisionKey)
    }

    // Keep an older grant configuration closed even if saving the new setup fails.
    func holdReturnedUploadConfiguration(at revision: Double) {
        saveCloudUploadSwitch(false)
        UserDefaults.standard.set(revision, forKey: DirectWatchSettings.revisionKey)
    }

    func allowsReturnedUpload(at revision: Double) -> Bool {
        cloudUploadEnabled && returnedUploadSettingsRevision == revision
            && UserDefaults.standard.object(forKey: DirectWatchUploadSettings.enabledKey) as? Bool == true
    }

    func receiveConfiguration(
        _ payload: [String: Any], nightscout: DirectWatchNightscoutConfiguration?, forReturnedGrant: Bool
    ) {
        let enabled = payload[DirectWatchUploadSettings.enabledKey] as? Bool
        if forReturnedGrant { cloudUploadEnabled = false }
        else if let enabled { saveCloudUploadSwitch(enabled) }
        let saved = nightscout.map {
            nightscoutUploader.receiveConfiguration($0, from: payload, requirePersistence: forReturnedGrant)
        } ?? false
        let savedShare = dexcomShareUploader.receiveConfiguration(payload, requirePersistence: forReturnedGrant)
        // No returned grant for OpenGlück: once the iPhone collects again, it uploads these readings itself.
        openGluckUploader.receiveConfiguration(payload)
        if forReturnedGrant, let revision = nightscout?.revision {
            let shareReady = savedShare && DirectWatchDexcomShareUploader.configuration(in: payload)?.returnedGrantID == nightscout?.returnedGrantID
                && dexcomShareUploader.isReady(forRevision: revision)
            saveCloudUploadSwitch(enabled == true && (saved || shareReady))
            if cloudUploadEnabled { retryPendingUploads() }
        }
    }

    private func saveCloudUploadSwitch(_ enabled: Bool) {
        cloudUploadEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DirectWatchUploadSettings.enabledKey)
    }

    func singleLinkReadyServices(revision: Double) -> Set<DirectWatchUploadService> {
        var services: Set<DirectWatchUploadService> = []
        if nightscoutUploader.isReady(forRevision: revision) { services.insert(.nightscout) }
        if dexcomShareUploader.isReady(forRevision: revision) { services.insert(.dexcomShare) }
        if openGluckUploader.isReady(forRevision: revision) { services.insert(.openGluck) }
        return services
    }

    func restoreSingleLinkUploads(revision: Double?) {
        cloudUploadEnabled = revision.map { !singleLinkReadyServices(revision: $0).isEmpty } ?? false
    }

    func receiveSingleLinkUploadConfiguration(_ settings: DirectWatchMessages.GrantRequest.Settings, grantSaved: Bool) {
        // Hold both providers while their settings and credentials are saved.
        cloudUploadEnabled = false
        let encoder = JSONEncoder()
        var payload: [String: Any] = [:]
        payload[DirectWatchUploadSettings.nightscoutConfigurationKey] = try? encoder.encode(settings.nightscout)
        if let credentials = settings.credentials {
            payload[DirectWatchUploadSettings.nightscoutCredentialsKey] = try? encoder.encode(credentials)
        }
        if let share = settings.dexcomShare {
            payload[DirectWatchUploadSettings.dexcomShareConfigurationKey] = try? encoder.encode(share)
        }
        if let credentials = settings.dexcomShareCredentials {
            payload[DirectWatchUploadSettings.dexcomShareCredentialsKey] = try? encoder.encode(credentials)
        }
        if let openGluck = settings.openGluck {
            payload[DirectWatchUploadSettings.openGluckConfigurationKey] = try? encoder.encode(openGluck)
        }
        if let credentials = settings.openGluckCredentials {
            payload[DirectWatchUploadSettings.openGluckCredentialsKey] = try? encoder.encode(credentials)
        }
        _ = nightscoutUploader.receiveConfiguration(payload, requirePersistence: true)
        dexcomShareUploader.receiveConfiguration(payload, requirePersistence: true)
        openGluckUploader.receiveConfiguration(payload)
        guard grantSaved else { return }
        restoreSingleLinkUploads(revision: settings.nightscout.revision)
        if cloudUploadEnabled { retryPendingUploads() }
    }

    /// Mark ownership for each service only if its queue saved the reading.
    func stageReading(_ reading: DirectWatchBgReading, alongside readings: [DirectWatchBgReading],
                      phoneReachable: Bool, phoneSyncDisabled: Bool,
                      services: Set<DirectWatchUploadService>) -> DirectWatchUploadOwnership {
        let collectedAt = reading.watchCollectedAt ?? .distantPast
        let candidate = DirectWatchUploadOwnership(
            nightscout: services.contains(.nightscout) && nightscoutUploader.shouldOwnNewReading(
                collectedAt: collectedAt, phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled),
            dexcomShare: services.contains(.dexcomShare) && dexcomShareUploader.shouldOwnNewReading(
                collectedAt: collectedAt, phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled),
            openGluck: services.contains(.openGluck) && openGluckUploader.shouldOwnNewReading(
                collectedAt: collectedAt, phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled))
        let previous: () -> DirectWatchBgReading? = {
            readings.first { $0.timeStamp < reading.timeStamp && $0.physicalSensorSessionId == reading.physicalSensorSessionId }
        }
        let nightscout = candidate.nightscout && nightscoutUploader.stageReading(reading, previous: previous)
        let dexcomShare = candidate.dexcomShare && dexcomShareUploader.stageReading(reading, previous: previous)
        let openGluck = candidate.openGluck && openGluckUploader.stageReading(reading)
        return DirectWatchUploadOwnership(nightscout: nightscout, dexcomShare: dexcomShare, openGluck: openGluck)
    }

    // Only the matching ownership flag can confirm a staged upload after a restart.
    func reconcileStagedReadings(in readings: [DirectWatchBgReading]) {
        nightscoutUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchNightscoutOwned == true }.map(\.id)))
        dexcomShareUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchDexcomShareOwned == true }.map(\.id)))
        openGluckUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchOpenGluckOwned == true }.map(\.id)))
    }

    func retryPendingUploads() {
        nightscoutUploader.retryPendingUploads()
        dexcomShareUploader.retryPendingUploads()
        openGluckUploader.retryPendingUploads()
    }
}
