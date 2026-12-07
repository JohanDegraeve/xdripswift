//
//  DirectWatchUploadCoordinator.swift
//  xDrip Watch App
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
    @Published private(set) var cloudUploadEnabled = false

    init(nightscoutUploader: DirectWatchNightscoutUploader? = nil,
         dexcomShareUploader: DirectWatchDexcomShareUploader? = nil) {
        let nightscoutUploader = nightscoutUploader ?? DirectWatchNightscoutUploader()
        let dexcomShareUploader = dexcomShareUploader ?? DirectWatchDexcomShareUploader()
        self.nightscoutUploader = nightscoutUploader
        self.dexcomShareUploader = dexcomShareUploader
        // Restore the switch so the Watch can resume uploads after a restart while the iPhone is away.
        cloudUploadEnabled = UserDefaults.standard.object(forKey: DirectWatchUploadSettings.enabledKey) as? Bool
            ?? (nightscoutUploader.isConfiguredToUpload || dexcomShareUploader.isConfiguredToUpload)
        nightscoutUploader.onStatusChange = { [weak self] in self?.objectWillChange.send() }
        dexcomShareUploader.onStatusChange = { [weak self] in self?.objectWillChange.send() }
    }

    var isUploading: Bool { nightscoutUploader.isUploading || dexcomShareUploader.isUploading }
    var statusPayload: [String: Any] {
        [DirectWatchUploadSettings.statusKey: nightscoutUploader.statusPayload
            .merging(dexcomShareUploader.statusPayload, uniquingKeysWith: { _, new in new })]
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
                   status: dexcomShareUploader.readingStatus(forId: reading.id)), reading.watchDexcomShareOwned)
        ]
        return candidates.compactMap { row, watchOwned in
            switch row.status {
            case .pending, .uploaded, .error: return row
            case .disabled, .notTracked: return watchOwned == true ? row : nil
            }
        }
    }

    var returnedNightscoutSettingsRevision: Double {
        UserDefaults.standard.double(forKey: DirectWatchSettings.revisionKey)
    }

    // Keep an older grant configuration closed even if saving the new setup fails.
    func holdReturnedNightscoutConfiguration(at revision: Double) {
        saveCloudUploadSwitch(false)
        UserDefaults.standard.set(revision, forKey: DirectWatchSettings.revisionKey)
    }

    func restoresReturnedNightscout(at revision: Double) -> Bool {
        cloudUploadEnabled && returnedNightscoutSettingsRevision == revision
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
        if forReturnedGrant {
            saveCloudUploadSwitch(saved && enabled == true)
            if cloudUploadEnabled { nightscoutUploader.retryPendingUploads() }
        }
        dexcomShareUploader.receiveConfiguration(payload)
    }

    private func saveCloudUploadSwitch(_ enabled: Bool) {
        cloudUploadEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DirectWatchUploadSettings.enabledKey)
    }

    func restoreSingleLinkNightscout(revision: Double?) {
        cloudUploadEnabled = revision.map { nightscoutUploader.isReady(forRevision: $0) } ?? false
    }

    func receiveSingleLinkNightscoutConfiguration(_ settings: DirectWatchMessages.GrantRequest.Settings, grantSaved: Bool) {
        // Hold sends while the uploader saves configuration and Keychain credentials.
        cloudUploadEnabled = false
        guard let configurationData = try? JSONEncoder().encode(settings.nightscout) else { return }
        var payload: [String: Any] = [DirectWatchUploadSettings.nightscoutConfigurationKey: configurationData]
        if let credentials = settings.credentials {
            payload[DirectWatchUploadSettings.nightscoutCredentialsKey] = try? JSONEncoder().encode(credentials)
        }
        guard nightscoutUploader.receiveConfiguration(payload, requirePersistence: true), grantSaved else { return }
        restoreSingleLinkNightscout(revision: settings.nightscout.revision)
        if cloudUploadEnabled { nightscoutUploader.retryPendingUploads() }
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
                collectedAt: collectedAt, phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled))
        let previous: () -> (timeStamp: Date, mgDl: Double)? = {
            readings.first { $0.timeStamp < reading.timeStamp && $0.physicalSensorSessionId == reading.physicalSensorSessionId }
                .map { ($0.timeStamp, $0.mgDl) }
        }
        let nightscout = candidate.nightscout && nightscoutUploader.stageReading(
            id: reading.id, timeStamp: reading.timeStamp, mgDl: reading.mgDl, previous: previous)
        let dexcomShare = candidate.dexcomShare && dexcomShareUploader.stageReading(
            id: reading.id, timeStamp: reading.timeStamp, mgDl: reading.mgDl, collectedAt: reading.watchCollectedAt, previous: previous)
        return DirectWatchUploadOwnership(nightscout: nightscout, dexcomShare: dexcomShare)
    }

    // Only the matching ownership flag can confirm a staged upload after a restart.
    func reconcileStagedReadings(in readings: [DirectWatchBgReading]) {
        nightscoutUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchNightscoutOwned == true }.map(\.id)))
        dexcomShareUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchDexcomShareOwned == true }.map(\.id)))
    }

    func retryPendingUploads() {
        nightscoutUploader.retryPendingUploads()
        dexcomShareUploader.retryPendingUploads()
    }
}
