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
        return services
    }

    /// Until its queue can be read, an uploader accepts nothing. Then the queue is compared with the whole archive.
    /// Returns whether one could be read again.
    @discardableResult
    func readQueuesAgain(in readings: [DirectWatchBgReading], pendingIDs: Set<String>) -> Bool {
        guard [nightscoutUploader.readStoreAgain(), dexcomShareUploader.readStoreAgain()].contains(true) else { return false }
        compareQueues(with: readings, pendingIDs: pendingIDs)
        return true
    }

    var hasNoSettings: Bool { nightscoutUploader.hasNoSettings || dexcomShareUploader.hasNoSettings }

    /// Of the settings that each uploader has saved. Nil for those of a manual handoff.
    var settingsRevisions: [Double?] { [nightscoutUploader.settingsRevision, dexcomShareUploader.settingsRevision] }

    /// Whether the automatic mode would still send to another address or account than the one in a general message.
    func hasOtherDestination(than payload: [String: Any]) -> Bool {
        nightscoutUploader.hasOtherDestination(than: payload) || dexcomShareUploader.hasOtherDestination(than: payload)
    }

    func compareQueues(with readings: [DirectWatchBgReading], pendingIDs: Set<String>) {
        reconcileStagedReadings(in: readings)
        // The app can have ended after the iPhone confirmed readings and before their uploads were given back.
        giveBack(in: readings, except: pendingIDs)
    }

    func restoreSingleLinkUploads(revision: Double?) {
        cloudUploadEnabled = revision.map { !singleLinkReadyServices(revision: $0).isEmpty } ?? false
    }

    /// Returns whether each enabled service has accepted its settings.
    @discardableResult
    func receiveSingleLinkUploadConfiguration(_ settings: DirectWatchMessages.GrantRequest.Settings, grantSaved: Bool) -> Bool {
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
        if let spacing = settings.uploadSpacing { nightscoutUploader.spaceAutomaticDeliveries(minutesApart: spacing.nightscoutMinutes) }
        let nightscoutAccepted = nightscoutUploader.receiveConfiguration(payload, requirePersistence: true)
        let shareAccepted = dexcomShareUploader.receiveConfiguration(payload, requirePersistence: true)
        let isAccepted = (nightscoutAccepted || !settings.nightscout.enabled) && (shareAccepted || settings.dexcomShare?.enabled != true)
        guard grantSaved else { return isAccepted }
        restoreSingleLinkUploads(revision: settings.nightscout.revision)
        if cloudUploadEnabled { retryPendingUploads() }
        return isAccepted
    }

    /// The same for the automatic handoff. The Watch asks for its settings again until they are accepted.
    func receiveAutomaticSettings(_ settings: DirectWatchMessages.GrantRequest.Settings, savedRevision: Double?) -> DirectWatchAutoHandoffController.Settings {
        // Older upload settings are left out. The alerts have their own date.
        let isCurrent = settings.nightscout.revision >= savedRevision ?? 0
        let isAccepted = isCurrent && receiveSingleLinkUploadConfiguration(settings, grantSaved: true)
        return .init(alerts: settings.alerts, adjustment: settings.watchCollectionAdjustment,
                     uploadRevision: isCurrent ? settings.nightscout.revision : nil, uploadSpacing: settings.uploadSpacing,
                     isComplete: isAccepted, wasRefused: isCurrent && !isAccepted)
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
        let previous: () -> DirectWatchBgReading? = {
            readings.first { $0.timeStamp < reading.timeStamp && $0.physicalSensorSessionId == reading.physicalSensorSessionId }
        }
        let nightscout = candidate.nightscout && nightscoutUploader.stageReading(reading, previous: previous)
        let dexcomShare = candidate.dexcomShare && dexcomShareUploader.stageReading(reading, previous: previous)
        return DirectWatchUploadOwnership(nightscout: nightscout, dexcomShare: dexcomShare)
    }

    // Only the matching ownership flag can confirm a staged upload after a restart. An automatic reading has none.
    func reconcileStagedReadings(in readings: [DirectWatchBgReading]) {
        nightscoutUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchNightscoutOwned == true || $0.isAutomatic == true }.map(\.id)))
        dexcomShareUploader.reconcileStagedReadings(committedIDs: Set(readings.lazy.filter { $0.watchDexcomShareOwned == true || $0.isAutomatic == true }.map(\.id)))
    }

    // MARK: - Automatic handoff

    /// Queues a live reading, until the iPhone confirms that it has it. The result marks the services for which the reading is
    /// left out, because it is too close to another one. While the iPhone answers, it is faster than `phoneAnswerTime`.
    func stageAutomaticReading(_ reading: DirectWatchBgReading, alongside readings: [DirectWatchBgReading], phoneReachable: Bool,
                               services: Set<DirectWatchUploadService>, spacing: DirectWatchUploadSpacing?, now: Date = .now) -> DirectWatchUploadOwnership {
        func isLeftOut(_ flag: KeyPath<DirectWatchBgReading, Bool?>, _ minutes: Double?) -> Bool {
            guard let minutes else { return false }
            return readings.contains {
                $0.isAutomatic == true && $0[keyPath: flag] != true && $0.physicalSensorSessionId == reading.physicalSensorSessionId
                    && abs($0.timeStamp.timeIntervalSince(reading.timeStamp)) < minutes * 60
            }
        }
        let leftOut = DirectWatchUploadOwnership(nightscout: isLeftOut(\.watchNightscoutOwned, spacing?.nightscoutMinutes),
                                                 dexcomShare: isLeftOut(\.watchDexcomShareOwned, spacing?.dexcomShareMinutes))
        // The iPhone can have the same history with other times.
        guard !reading.isWatchBackfill else { return leftOut }
        // It was collected now, so after the uploads were turned on. The clock can have been set back since then.
        let collectedAt = Date.distantFuture
        let previous: () -> DirectWatchBgReading? = {
            readings.first { $0.timeStamp < reading.timeStamp && $0.physicalSensorSessionId == reading.physicalSensorSessionId }
        }
        let answerBy = phoneReachable ? now.addingTimeInterval(Self.phoneAnswerTime) : nil
        if !leftOut.nightscout, services.contains(.nightscout),
           nightscoutUploader.shouldOwnNewReading(collectedAt: collectedAt, phoneReachable: false, phoneSyncDisabled: false),
           nightscoutUploader.stageReading(reading, previous: previous), let answerBy {
            nightscoutUploader.holdDelivery(reading.id, until: answerBy)
        }
        if !leftOut.dexcomShare, services.contains(.dexcomShare),
           dexcomShareUploader.shouldOwnNewReading(collectedAt: collectedAt, phoneReachable: false, phoneSyncDisabled: false),
           dexcomShareUploader.stageReading(reading, previous: previous), let answerBy {
            dexcomShareUploader.holdDelivery(reading.id, until: answerBy)
        }
        return leftOut
    }

    private static let phoneAnswerTime: TimeInterval = 45

    /// The reading as the iPhone gets it. For each service it says whether and where it was sent. The iPhone decides on all others.
    func forPhone(_ reading: DirectWatchBgReading) -> DirectWatchBgReading {
        guard reading.isAutomatic == true else { return reading }
        var reading = reading
        let (nightscout, dexcomShare) = (nightscoutUploader.sentDestination(of: reading.id), dexcomShareUploader.sentDestination(of: reading.id))
        reading.watchNightscoutOwned = nightscout != nil
        reading.watchDexcomShareOwned = dexcomShare != nil
        reading.uploadDestinations = [nightscout, dexcomShare].compactMap { $0 }
        return reading
    }

    /// The iPhone has saved these automatic readings, so it uploads what was not sent. When an answer was lost, both send one.
    /// Nightscout replaces an entry with the same time and type. Dexcom Share reports the same second as a duplicate, which
    /// nobody has tested with two devices.
    func giveBack(_ ids: Set<String>) {
        nightscoutUploader.giveBack(ids)
        dexcomShareUploader.giveBack(ids)
    }

    /// `pendingIDs` still wait for the iPhone.
    func giveBack(in readings: [DirectWatchBgReading], except pendingIDs: Set<String>) {
        giveBack(Set(readings.lazy.filter { $0.isAutomatic == true && !pendingIDs.contains($0.id) }.map(\.id)))
    }

    func retryPendingUploads() {
        nightscoutUploader.retryPendingUploads()
        dexcomShareUploader.retryPendingUploads()
    }
}
