//
//  DirectWatchBridge.swift
//  xdripswift
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import CryptoKit

// MARK: - Collection policy

enum DirectWatchCollectionPolicy {
    static let phoneLinkTimeout: TimeInterval = 60
    static let liveSyncReplyTimeout: TimeInterval = 30

    /// Resume starts a new wait. A later Bluetooth connection resets it again.
    static func counterReference(resumedAt: Date?, lastConnectedAt: Date?) -> Date? {
        [resumedAt, lastConnectedAt].compactMap { $0 }.max()
    }

    static func counterElapsed(resumedAt: Date?, lastConnectedAt: Date?, isPaused: Bool, now: Date) -> TimeInterval? {
        guard !isPaused, let reference = counterReference(resumedAt: resumedAt, lastConnectedAt: lastConnectedAt) else { return nil }
        return max(0, now.timeIntervalSince(reference))
    }

}

// MARK: - Local Watch alert policy

/// Send the full daily schedule so crossing midnight or leaving the phone behind does not
/// leave the Watch using yesterday's threshold. Values are always stored in mg/dL.
/// Phone enabled/disabled flags are intentionally omitted. Only the Watch switches decide
/// whether these thresholds can issue local notifications.
struct DirectWatchAlertEntry: Codable, Equatable {
    let startMinute: Int
    let threshold: Double

    var isValid: Bool { (0..<1440).contains(startMinute) && threshold.isFinite && threshold > 0 }

    static func current(in entries: [Self]?, at date: Date, calendar: Calendar = .current) -> Self? {
        guard let entries, !entries.isEmpty, entries.allSatisfy(\.isValid) else { return nil }
        let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        let sorted = entries.sorted { $0.startMinute < $1.startMinute }
        return sorted.last { $0.startMinute <= minute } ?? sorted.last
    }
}

enum DirectWatchAlertPolicy {
    enum GlucoseAlert: String { case urgentLow, low }

    /// Queued transfers do not prove a live connection. Only successful live exchanges
    /// advance this clock. At exactly sixty seconds the phone still owns notifications.
    static func mayNotify(collecting: Bool, lastPhoneContact: Date?, now: Date) -> Bool {
        collecting && (lastPhoneContact.map { now.timeIntervalSince($0) > DirectWatchCollectionPolicy.phoneLinkTimeout } ?? true)
    }

    /// The limit that a value is below. The lower one counts first.
    static func level(value: Double, urgent: DirectWatchAlertEntry?, low: DirectWatchAlertEntry?,
                      urgentEnabled: Bool, lowEnabled: Bool) -> GlucoseAlert? {
        if urgentEnabled, let urgent, value < urgent.threshold { return .urgentLow }
        if lowEnabled, let low, value < low.threshold { return .low }
        return nil
    }

    static func glucoseAlert(value: Double, measuredAt: Date, now: Date, isBackfill: Bool = false,
                             urgent: DirectWatchAlertEntry?, low: DirectWatchAlertEntry?,
                             urgentEnabled: Bool, lowEnabled: Bool,
                             lastUrgent: Date?, lastLow: Date?) -> GlucoseAlert? {
        let age = now.timeIntervalSince(measuredAt)
        // A recovered reading belongs to history even when its timestamp is still recent.
        guard !isBackfill, value.isFinite, value > 0, age >= -60,
              age <= ConstantsDirectWatch.readingDelayedAfter else { return nil }
        func cooledDown(_ date: Date?) -> Bool {
            date.map { now.timeIntervalSince($0) >= ConstantsDirectWatch.glucoseAlertRepeatInterval } ?? true
        }
        switch level(value: value, urgent: urgent, low: low, urgentEnabled: urgentEnabled, lowEnabled: lowEnabled) {
        // Never downgrade an urgent condition to Low while its repeat timer is active.
        case .urgentLow: return cooledDown(lastUrgent) ? .urgentLow : nil
        case .low: return cooledDown(lastLow) && cooledDown(lastUrgent) ? .low : nil
        case nil: return nil
        }
    }

    /// A pending OS notification cannot run a reachability check at delivery time. Move its
    /// deadline on each live exchange so it can never fire inside the recent-contact window.
    static func missedReadingDeadline(collectedAt: Date, lastPhoneContact: Date?) -> Date {
        let missed = collectedAt.addingTimeInterval(ConstantsDirectWatch.missedReadingNotificationDelay)
        return max(missed, lastPhoneContact?.addingTimeInterval(DirectWatchCollectionPolicy.phoneLinkTimeout + 1) ?? missed)
    }

    /// An alert that is overdue was already shown, unless the user has just turned these alerts on.
    static func schedulesMissedReading(deadline: Date, turnedOnAt: Date?, now: Date) -> Bool {
        deadline > now || turnedOnAt.map { $0 >= deadline && (0..<60).contains(now.timeIntervalSince($0)) } == true
    }
}

// MARK: - Setup and cross-device controls

/// A separate clock keeps offline Watch choices independent of phone configuration updates.
/// UUID ordering resolves simultaneous changes consistently on both devices.
struct DirectWatchCollectionControl: Codable, Equatable {
    let connection: DirectWatchConnectionIdentity
    let isPaused: Bool
    let revision: Double
    let id: String
    // Optional for controls saved before the resume counter was introduced.
    let changedAt: Date?

    init(connection: DirectWatchConnectionIdentity, isPaused: Bool,
         previousRevision: Double = 0, now: Date = .now) {
        self.connection = connection
        self.isPaused = isPaused
        revision = max(now.timeIntervalSince1970, previousRevision + 1)
        id = UUID().uuidString
        changedAt = now
    }

    func resumedAt(for connection: DirectWatchConnectionIdentity?) -> Date? {
        self.connection == connection && !isPaused ? changedAt : nil
    }

    func isNewer(than previous: DirectWatchCollectionControl?) -> Bool {
        guard revision.isFinite, revision > 0 else { return false }
        guard let previous else { return true }
        return revision > previous.revision || (revision == previous.revision && id > previous.id)
    }

    func supersedes(_ previous: Self?, for connection: DirectWatchConnectionIdentity?) -> Bool {
        self.connection == connection && isNewer(than: previous?.connection == connection ? previous : nil)
    }

    static func decode(_ payload: [String: Any]) -> DirectWatchCollectionControl? {
        guard let data = payload["directWatchCollectionControl"] as? Data, data.count <= 2048,
              let control = try? JSONDecoder().decode(Self.self, from: data),
              control.revision.isFinite, control.revision > 0, UUID(uuidString: control.id) != nil else { return nil }
        return control
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return ["directWatchCollectionControl": data]
    }
}

/// Connection telemetry is separate from readings: an authenticated reading may follow later.
struct DirectWatchConnectionEvent: Codable {
    let connection: DirectWatchConnectionIdentity
    let connectedAt: Date
    let controlID: String?

    func matches(_ configuration: some DirectWatchSetup, control: DirectWatchCollectionControl?, now: Date) -> Bool {
        connection == configuration.connectionIdentity && controlID == control?.id
            && connectedAt.timeIntervalSince1970.isFinite && connectedAt >= configuration.sensorStartDate
            && connectedAt <= now.addingTimeInterval(60)
    }

    static func decode(_ payload: [String: Any]) -> Self? {
        guard let data = payload["directWatchConnectionEvent"] as? Data, data.count <= 2048 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    var payload: [String: Any] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return ["directWatchConnectionEvent": data]
    }
}

// MARK: - Durable readings and local session boundaries

/// Local collection sessions use the time the Watch applies a choice, not the phone's request time.
struct DirectWatchCollectionSession: Codable, Equatable, Identifiable {
    let id: UUID
    // A single-link run uses the grant generation as its ID.
    let connection: DirectWatchConnectionIdentity?
    let startedAt: Date
    let isResume: Bool
    var endedAt: Date?
    var endedByPause: Bool = false
    // Preserve this identity after old acknowledged readings expire from the local history.
    // Otherwise the oldest retained reading would incorrectly look like the session's first.
    var firstReadingID: String? = nil

    static func permitsBackfill(_ reading: DirectWatchBgReading, startedAt: Date) -> Bool {
        !reading.isBackfilledInCollectedReadings || reading.timeStamp >= startedAt
    }

    static func readingsWithinSessions(
        _ readings: [DirectWatchBgReading], sessions: [Self]
    ) -> [DirectWatchBgReading] {
        let starts = Dictionary(sessions.map { ($0.id, $0.startedAt) }, uniquingKeysWith: { first, _ in first })
        return readings.filter { reading in
            // The automatic handoff already accepted this history, from after the iPhone's last reading.
            if reading.isAutomatic == true { return true }
            guard let id = reading.collectionSessionId, let start = starts[id] else { return true }
            return permitsBackfill(reading, startedAt: start)
        }
    }

    /// Acquisition times keep delayed phone sync and backfill timestamps separate from collection sessions.
    func intervalBefore(_ reading: DirectWatchBgReading, in readings: [DirectWatchBgReading]) -> TimeInterval? {
        guard reading.collectionSessionId == id, let collectedAt = reading.watchCollectedAt else { return nil }
        let previous = readings.lazy.filter {
            $0.collectionSessionId == id && $0.id != reading.id && !$0.isBackfilledInCollectedReadings
        }
            .compactMap(\.watchCollectedAt).filter { $0 < collectedAt }.max()
        guard previous != nil || firstReadingID == nil || firstReadingID == reading.id else { return nil }
        return max(0, collectedAt.timeIntervalSince(previous ?? startedAt))
    }

    static func update(_ sessions: inout [Self], collecting: Bool, connection: DirectWatchConnectionIdentity?,
                       paused: Bool, now: Date) {
        if let index = sessions.indices.last, sessions[index].endedAt == nil {
            if collecting, let connection, sessions[index].connection == connection { return }
            sessions[index].endedAt = now
            sessions[index].endedByPause = paused
        }
        if collecting, let connection {
            let isResume = sessions.last.map { $0.connection == connection && $0.endedByPause } ?? false
            sessions.append(Self(id: UUID(), connection: connection, startedAt: now, isResume: isResume))
        }
    }

    static func updateSingleLink(_ sessions: inout [Self], grantGeneration: UUID, collecting: Bool, now: Date) {
        if let index = sessions.lastIndex(where: { $0.id == grantGeneration && $0.connection == nil }) {
            if !collecting, sessions[index].endedAt == nil { sessions[index].endedAt = now }
        } else if collecting {
            update(&sessions, collecting: false, connection: nil, paused: false, now: now)
            sessions.append(Self(id: grantGeneration, connection: nil, startedAt: now, isResume: false))
        }
    }
}

/// Configuration sent over the existing setup channel. Credentials are carried separately
/// and written to the Watch Keychain; neither is stored in the collector's reading archive.
struct DirectWatchNightscoutConfiguration: Codable, Equatable, Sendable {
    static let version = 1
    let version: Int
    let revision: Double
    let enabled: Bool
    let destination: String?
    let schedule: String?
    let enabledSince: Date
    var returnedGrantID: DirectWatchPolicyControls.Grant.ID? = nil

    func scheduleIsOn(at date: Date, calendar: Calendar = .current) -> Bool {
        DirectWatchUploadSchedule.isOn(schedule, at: date, calendar: calendar)
    }

    static func normalizedDestination(_ value: String?, port: Int? = nil) -> String? {
        guard let value, var parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        parts.query = nil
        parts.fragment = nil
        if let port, port > 0 { parts.port = port }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string
    }
}

struct DirectWatchNightscoutCredentials: Codable, Equatable, Sendable {
    let secretHash: String?
    let token: String?
}

struct DirectWatchDexcomShareConfiguration: Codable, Equatable, Sendable {
    static let version = 1
    let version: Int
    let revision: Double
    let enabled: Bool
    var baseURL: String?
    let username: String?
    let serialNumber: String?
    let schedule: String?
    let enabledSince: Date

    var returnedGrantID: DirectWatchPolicyControls.Grant.ID? = nil

    func scheduleIsOn(at date: Date, calendar: Calendar = .current) -> Bool {
        DirectWatchUploadSchedule.isOn(schedule, at: date, calendar: calendar)
    }
}

enum DirectWatchUploadSchedule {
    static func isOn(_ schedule: String?, at date: Date, calendar: Calendar = .current) -> Bool {
        guard let schedule else { return true }
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return isOn(schedule, minute: (components.hour ?? 0) * 60 + (components.minute ?? 0))
    }

    // The first interval starts at midnight. Each saved transition flips the state.
    static func isOn(_ schedule: String, minute: Int) -> Bool {
        schedule.split(separator: "-").prefix { (Int($0) ?? 0) <= minute }.count.isMultiple(of: 2)
    }
}

/// Names an address or account in the messages about sent readings, without showing it.
enum DirectWatchUploadDestination {
    static func name(_ parts: String?...) -> String { String(parts.map { $0 ?? "" }.joined(separator: "\n").sha256().prefix(16)) }
}

struct DirectWatchDexcomShareCredentials: Codable, Equatable, Sendable {
    let username: String
    let password: String
}

enum DirectWatchUploadService: String, Codable, CaseIterable {
    case nightscout
    case dexcomShare
}

/// Which readings of an automatic handoff are uploaded. The iPhone decides it, and the Watch follows it.
struct DirectWatchUploadSpacing: Codable, Equatable {
    let nightscoutMinutes: Double
    let dexcomShareMinutes: Double
}

struct DirectWatchUploadRow: Identifiable {
    enum Status {
        case enabled, paused, disabled
    }

    let service: DirectWatchUploadService
    let title: String
    let status: Status
    var id: DirectWatchUploadService { service }
}

struct DirectWatchUploadOwnership {
    var nightscout = false
    var dexcomShare = false
}

enum DirectWatchUploadRouting {
    static func shouldOwnReading(enabled: Bool, configurationReady: Bool, queueHasCapacity: Bool,
                                 collectedAt: Date, enabledSince: Date) -> Bool {
        enabled && configurationReady && queueHasCapacity && collectedAt >= enabledSince
    }

    static func shouldUploadFromPhone(service: DirectWatchUploadService, watchNightscoutOwned: Bool,
                                      watchDexcomShareOwned: Bool) -> Bool {
        switch service {
        case .nightscout: return !watchNightscoutOwned
        case .dexcomShare: return !watchDexcomShareOwned
        }
    }
}

enum DirectWatchUploadSettings {
    static let enabledKey = "directWatch.cloudUploadEnabled"
    static let allowedKey = "directWatchCloudUploadAllowed"
    static let enabledSinceKey = "directWatch.cloudUploadEnabledSince"
    static let changed = Notification.Name("DirectWatchCloudUploadSettingsChanged")
    static let statusKey = "directWatchUploadStatus"

    // Keep the established Nightscout transport keys so an installed Watch can accept a
    // configuration update from this iPhone without coupling glucose delivery to uploads.
    static let nightscoutConfigurationKey = "directWatch.nightscoutConfiguration"
    static let nightscoutCredentialsKey = "directWatch.nightscoutCredentials"
    static let nightscoutEnabledSinceKey = "directWatch.nightscoutEnabledSince"
    static let dexcomShareConfigurationKey = "directWatch.dexcomShareConfiguration"
    static let dexcomShareCredentialsKey = "directWatch.dexcomShareCredentials"
    static let dexcomShareEnabledSinceKey = "directWatch.dexcomShareEnabledSince"
    static let blockPhoneSyncKey = "directWatch.blockPhoneImport"
}

struct DirectWatchUploadServiceStatus: Equatable {
    let service: DirectWatchUploadService
    let isReady: Bool
    let pending: Int
    let hasError: Bool
    let lastUpload: Date?

    var payload: [String: Any] {
        var result: [String: Any] = ["enabled": isReady, "pending": pending, "hasError": hasError]
        if let lastUpload { result["lastUpload"] = lastUpload.timeIntervalSince1970 }
        return [service.rawValue: result]
    }
}

enum DirectWatchUploadRetry {
    static let maximumDelay: TimeInterval = 60 * 60
    static let scheduleCheckInterval: TimeInterval = 5 * 60

    static func delay(afterFailures failures: Int) -> TimeInterval {
        min(maximumDelay, pow(2, Double(min(failures, 11))) * 15)
    }

    /// A later time than any delay is from before the clock was set back.
    static func isDue(_ date: Date?, at now: Date) -> Bool {
        date.map { $0 <= now || $0 > now.addingTimeInterval(maximumDelay) } ?? true
    }
}

/// Readings of an automatic handoff that a service didn't accept. The uploads go on with the others. After an hour, it gets them again.
struct DirectWatchRefusedReadings {
    static var retryDelay: TimeInterval = 60 * 60
    private(set) var dates = Set<Date>()
    private var retryAt: Date?

    mutating func insert(_ date: Date) {
        if dates.isEmpty { retryAt = Date(timeIntervalSinceNow: Self.retryDelay) }
        dates.insert(date)
    }

    mutating func forgetWhenDue() {
        if DirectWatchUploadRetry.isDue(retryAt, at: .now) { self = .init() }
    }
}

/// Without a network or while the service is down, every waiting reading would fail on its own. One attempt is enough to notice
/// whether it is back.
struct DirectWatchUploadPause {
    static let longest: TimeInterval = 15 * 60
    private var failures = 0
    private(set) var until: Date?

    mutating func requestEnded(hasAnswer: Bool, at now: Date = .now) {
        failures = hasAnswer ? 0 : failures + 1
        until = hasAnswer ? nil : now.addingTimeInterval(min(Self.longest, DirectWatchUploadRetry.delay(afterFailures: failures)))
    }

    /// The service itself is down or wants fewer requests. Dexcom Share also uses 500 for answers about one request, with a code.
    static func isOutage(_ answer: (data: Data, response: URLResponse)) -> Bool {
        guard let status = (answer.response as? HTTPURLResponse)?.statusCode, status == 429 || status >= 500 else { return false }
        return status != 500 || ((try? JSONSerialization.jsonObject(with: answer.data)) as? [String: Any])?["Code"] == nil
    }

    /// For a new reading or changed settings.
    mutating func allowAttempt() { until = nil }

    func isOver(at now: Date = .now) -> Bool { DirectWatchUploadRetry.isDue(until, at: now) }
}

enum DirectWatchServiceReadingStatus: Equatable {
    case disabled, notTracked, pending, uploaded, error
}

// MARK: - Phone settings and validated collector telemetry

/// Only the configured binding owns these settings. This never alters glucose provenance in Core Data.
enum DirectWatchSettings {
    static let changed = Notification.Name("DirectWatchConfigurationChanged")
    static let statusChanged = Notification.Name("DirectWatchStatusChanged")
    private static let watchStandbyKey = "directWatch.watchStandby"
    static let requestLogs = Notification.Name("DirectWatchRequestLogs")
    static let logsChanged = Notification.Name("DirectWatchLogsChanged")
    static let logRequestIDKey = "directWatchLogRequestID"
    static let logDataKey = "directWatchLogData"
    static let logsRequestedDateKey = "directWatch.logsRequestedDate"
    static let logsReceivedDateKey = "directWatch.logsReceivedDate"
    static let logsFailedKey = "directWatch.logsFailed"
    static let collectionControlKey = "directWatch.collectionControl"
    static let collectionControlClockKey = "directWatch.collectionControlClock"
    static let configurationKey = "directWatch.configuration.v1"
    static let pausedKey = "directWatch.pausedPhoneTransmitter"
    static let revisionKey = "directWatch.configurationRevision"
    static let lastConnectedDateKey = "directWatch.lastConnectedDate"
    static let lastCollectedDateKey = "directWatch.lastCollectedDate"
    static let lastContactDateKey = "directWatch.lastContactDate"
    static let lastStatusKey = "directWatch.lastStatus"
    static let lastStatusDateKey = "directWatch.lastStatusDate"
    static let unavailableReasonKey = "directWatch.unavailableReason"

    static var readingImportBlocked: Bool { UserDefaults.standard.bool(forKey: DirectWatchUploadSettings.blockPhoneSyncKey) }
    static func blockReadingImport(_ blocked: Bool) {
        guard DirectWatchPolicyControls.canSetTestingOverride(
            blocked, watchCollectionActive: configuration.map { watchCollectionIsActive(for: $0.transmitterID) } == true
        ) else { return }
        UserDefaults.standard.set(blocked, forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        advanceRevision()
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    static var collectionControl: DirectWatchCollectionControl? {
        UserDefaults.standard.data(forKey: collectionControlKey)
            .flatMap { try? JSONDecoder().decode(DirectWatchCollectionControl.self, from: $0) }
    }

    static var watchIsPaused: Bool {
        guard let configuration, let control = collectionControl,
              control.connection == configuration.connectionIdentity else { return false }
        return control.isPaused
    }

    static func watchCollectionIsActive(for transmitterID: String,
                                        family: DirectWatchTransmitterFamily? = nil) -> Bool {
        guard let configuration, configuration.transmitterID == transmitterID else { return false }
        if let family, configuration.transmitterFamily != family { return false }
        return !watchIsPaused && UserDefaults.standard.string(forKey: unavailableReasonKey) == nil
    }

    private static var controlState: DirectWatchDualLinkPolicy.PhoneControlState {
        (binding: configuration?.connectionIdentity, control: collectionControl,
         clock: UserDefaults.standard.double(forKey: collectionControlClockKey))
    }

    static func pauseWatch(_ paused: Bool) {
        DirectWatchDualLinkPolicy.setWatchPausedFromPhone(paused, state: controlState, saveAcceptedControl: saveAcceptedControl)
    }

    @discardableResult static func receiveCollectionControl(_ control: DirectWatchCollectionControl) -> Bool {
        DirectWatchDualLinkPolicy.receivePhoneControl(control, state: controlState, saveAcceptedControl: saveAcceptedControl)
    }

    private static func saveAcceptedControl(_ control: DirectWatchCollectionControl) -> Bool {
        guard let data = try? JSONEncoder().encode(control) else { return false }
        UserDefaults.standard.set(data, forKey: collectionControlKey)
        UserDefaults.standard.set(max(control.revision, UserDefaults.standard.double(forKey: collectionControlClockKey)), forKey: collectionControlClockKey)
        if control.isPaused { clearTestingOverrides() }
        notifyConfigurationChanged()
        return true
    }

    /// Test-only phone overrides must never outlive the Watch collection they control.
    @discardableResult private static func clearTestingOverrides() -> Bool {
        let defaults = UserDefaults.standard
        guard DirectWatchPolicyControls.shouldClearOverrides(
            storedPhonePauseID: defaults.string(forKey: pausedKey), readingImportBlocked: readingImportBlocked
        ) else { return false }
        defaults.removeObject(forKey: pausedKey)
        defaults.set(false, forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
        advanceRevision()
        return true
    }

    static func resetTestingOverridesIfCollectionUnavailable() {
        if let configuration, watchCollectionIsActive(for: configuration.transmitterID) { return }
        guard clearTestingOverrides() else { return }
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    /// Connection events carry the current control identity. Old queued events cannot reset a
    /// resume counter for a later pause/resume choice or for another Bluetooth slot.
    static func recordConnection(_ event: DirectWatchConnectionEvent, now: Date = .now) {
        guard let configuration, let connectedAt = DirectWatchPolicyControls.recordConnection(
            event, configuration: configuration, control: collectionControl,
            lastConnectedAt: UserDefaults.standard.object(forKey: lastConnectedDateKey) as? Date, now: now
        ) else { return }
        UserDefaults.standard.set(connectedAt, forKey: lastConnectedDateKey)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    static func advanceRevision(now: Date = .now, in defaults: UserDefaults = .standard) {
        DirectWatchCompatibility.migrateSettings(in: defaults)
        defaults.set(max(now.timeIntervalSince1970, defaults.double(forKey: revisionKey) + 1), forKey: revisionKey)
    }

    /// Communication can be fresh while glucose is stale. Only acknowledged reading batches
    /// supply latestReadingAt. A heartbeat updates contact time without making readings green.
    static func recordContact(latestReadingAt: Date? = nil, now: Date = .now, in defaults: UserDefaults = .standard) {
        DirectWatchCompatibility.migrateSettings(in: defaults)
        defaults.set(now, forKey: lastContactDateKey)
        if let latestReadingAt, latestReadingAt <= now.addingTimeInterval(60) {
            let previous = defaults.object(forKey: lastCollectedDateKey) as? Date ?? .distantPast
            defaults.set(max(previous, latestReadingAt), forKey: lastCollectedDateKey)
        }
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    static var configuration: DirectWatchConfiguration? {
        DirectWatchCompatibility.migrateSettings()
        return UserDefaults.standard.data(forKey: configurationKey).flatMap { try? JSONDecoder().decode(DirectWatchConfiguration.self, from: $0) }
    }

    @MainActor static func loadWatchStandby() throws -> DirectWatchPolicyControls.Standby? {
        guard let stored = UserDefaults.standard.object(forKey: watchStandbyKey) else { return nil }
        guard let data = stored as? Data else { throw DirectWatchSingleLinkPolicy.StandbyError.unavailable }
        return try JSONDecoder().decode(DirectWatchPolicyControls.Standby.self, from: data)
    }

    @MainActor static func saveWatchStandby(_ standby: DirectWatchPolicyControls.Standby) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(standby), forKey: watchStandbyKey)
    }

    static func writeJSONAtomically<T: Encodable>(_ value: @autoclosure () -> T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value()).write(to: url, options: .atomic)
    }

    /// One setup owns telemetry at a time. Reusing another slot/transmitter's reading age would
    /// make a newly added connection appear healthy before it has collected anything.
    static func clearTelemetry(in defaults: UserDefaults = .standard) {
        for key in [lastConnectedDateKey, lastCollectedDateKey, lastContactDateKey,
                    lastStatusKey, lastStatusDateKey, unavailableReasonKey] {
            defaults.removeObject(forKey: key)
        }
    }

    static func addConnection(_ configuration: DirectWatchConfiguration, phoneSlot: UInt8) -> Bool {
        guard DirectWatchDualLinkPolicy.addConnection(
            configuration, replacing: self.configuration, canBind: configuration.usesDistinctSlot(from: phoneSlot),
            saveSetup: persistSetup, readControlState: { controlState }, saveAcceptedControl: saveAcceptedControl
        ) else { return false }
        notifyConfigurationChanged()
        return true
    }

    static func removeConnection() {
        DirectWatchDualLinkPolicy.removeConnection(configuration, saveSetup: saveSetup)
    }

    static func saveSetup(_ change: DirectWatchPolicyControls.SetupChange<DirectWatchConfiguration>) {
        let migratedControl: DirectWatchCollectionControl?
        // A spelling change creates a new binding even though it targets the same G7.
        if let previous = configuration, previous.transmitterFamily == .g7,
           let next = change.configuration, next.transmitterFamily == .g7, !next.needsG7NameMigration,
           previous.needsG7NameMigration
                || (previous.slot == next.slot
                    && previous.transmitterID != next.transmitterID
                    && previous.transmitterID.caseInsensitiveCompare(next.transmitterID) == .orderedSame) {
            migratedControl = DirectWatchCollectionControl(connection: next.connectionIdentity, isPaused: watchIsPaused,
                                                           previousRevision: controlState.clock)
        } else {
            migratedControl = nil
        }
        persistSetup(change)
        if let migratedControl, saveAcceptedControl(migratedControl) { return }
        notifyConfigurationChanged()
    }

    private static func persistSetup(_ change: DirectWatchPolicyControls.SetupChange<DirectWatchConfiguration>) {
        UserDefaults.standard.set(change.configuration.flatMap { try? JSONEncoder().encode($0) }, forKey: configurationKey)
        advanceRevision()
        if change.clearTelemetry { clearTelemetry() }
        if change.clearTestingOverrides { clearTestingOverrides() }
    }

    private static func notifyConfigurationChanged() {
        NotificationCenter.default.post(name: changed, object: nil)
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    /// Status badges use the banner's reading age thresholds once the Watch configuration is available.
    static func readingStatus(at date: Date = .now) -> DirectWatchReadingStatus {
        guard let configuration, UserDefaults.standard.string(forKey: unavailableReasonKey) == nil else { return .off }
        let collected = (UserDefaults.standard.object(forKey: lastCollectedDateKey) as? Date)
            .flatMap { $0 >= configuration.sensorStartDate ? $0 : nil }
        return DirectWatchReadingStatus(isConfigured: true,
                                       isSuspended: false,
                                       latestReadingAt: collected, now: date, isPaused: watchIsPaused,
                                       resumedAt: collectionControl?.resumedAt(for: configuration.connectionIdentity),
                                       lastConnectedAt: UserDefaults.standard.object(forKey: lastConnectedDateKey) as? Date)
    }

    static func phoneIsPaused(_ transmitterID: String) -> Bool {
        configuration?.transmitterID == transmitterID && UserDefaults.standard.string(forKey: pausedKey) == transmitterID
    }

    static func pausePhone(_ paused: Bool, transmitterID: String) {
        DirectWatchCompatibility.migrateSettings()
        guard DirectWatchPolicyControls.canSetTestingOverride(
            paused, watchCollectionActive: watchCollectionIsActive(for: transmitterID)
        ) else { return }
        UserDefaults.standard.set(paused ? transmitterID : nil, forKey: pausedKey)
        advanceRevision()
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// Saved Watch telemetry belongs only to the matching sensor and Bluetooth family.
    static func diagnosticLines(transmitterID: String?, family: DirectWatchTransmitterFamily,
                                reachable: Bool, in defaults: UserDefaults = .standard) -> [String] {
        DirectWatchCompatibility.migrateSettings(in: defaults)
        let configuration = defaults.data(forKey: configurationKey)
            .flatMap { try? JSONDecoder().decode(DirectWatchConfiguration.self, from: $0) }
        guard let configuration else { return ["Direct to Watch: not configured"] }
        guard configuration.transmitterID.uppercased() == transmitterID?.uppercased(), configuration.transmitterFamily == family else {
            return ["Direct to Watch: not configured for this peripheral"]
        }
        let control = defaults.data(forKey: collectionControlKey)
            .flatMap { try? JSONDecoder().decode(DirectWatchCollectionControl.self, from: $0) }
        let paused = control?.connection == configuration.connectionIdentity && control?.isPaused == true
        let reason = defaults.string(forKey: unavailableReasonKey)
        let formatter = ISO8601DateFormatter()
        func date(_ key: String) -> String {
            (defaults.object(forKey: key) as? Date).map { formatter.string(from: $0) } ?? "nil"
        }
        return [
            "Direct to Watch: configured",
            "Watch Bluetooth slot: \(configuration.slot) (0x\(String(format: "%02X", configuration.slot)))",
            "Watch collection paused: \(paused)",
            "Watch collection suspended: \(reason != nil)",
            "Watch suspension reason: \(reason ?? "nil")",
            "Watch reachable now: \(reachable)",
            "Watch last reported status: \(defaults.string(forKey: lastStatusKey) ?? "nil")",
            "Watch status received: \(date(lastStatusDateKey))",
            "Watch last contact: \(date(lastContactDateKey))",
            "Watch last connected: \(date(lastConnectedDateKey))",
            "Watch last reading: \(date(lastCollectedDateKey))",
            "iPhone BLE collection paused for Watch testing: \(defaults.string(forKey: pausedKey) == configuration.transmitterID)",
            "Watch logs requested: \(date(logsRequestedDateKey))",
            "Watch logs received: \(date(logsReceivedDateKey))",
            "Watch log request failed: \(defaults.bool(forKey: logsFailedKey))"
        ]
    }

    static var receivedLogURL: URL {
        DirectWatchCompatibility.logURL(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    /// Requesting another export must not erase the last successful receipt or its file.
    static func recordLogRequest(queued: Bool, requestID: String? = nil, now: Date = .now, in defaults: UserDefaults = .standard) {
        defaults.set(queued ? now : nil, forKey: logsRequestedDateKey)
        defaults.set(!queued, forKey: logsFailedKey)
        var receipt: [String: Any] = [logsFailedKey: !queued]
        receipt[logRequestIDKey] = requestID
        NotificationCenter.default.post(name: logsChanged, object: nil, userInfo: receipt)
    }

    /// Call only after the incoming file has been saved. Transfer submission is not receipt.
    static func recordLogsReceived(requestID: String? = nil, data: Data? = nil, now: Date = .now, in defaults: UserDefaults = .standard) {
        defaults.set(now, forKey: logsReceivedDateKey)
        defaults.removeObject(forKey: logsRequestedDateKey)
        defaults.set(false, forKey: logsFailedKey)
        var receipt: [String: Any] = [:]
        receipt[logRequestIDKey] = requestID
        receipt[logDataKey] = data
        NotificationCenter.default.post(name: logsChanged, object: nil, userInfo: receipt)
    }
}



// MARK: - Shared status presentation

enum DirectWatchGlucoseTrend {
    static func classify(slopeMgDlPerMinute slope: Double) -> (ordinal: Int, direction: String) {
        switch slope {
        case ...(-3.5): return (7, "DoubleDown")
        case ...(-2): return (6, "SingleDown")
        case ...(-1): return (5, "FortyFiveDown")
        case ...1: return (4, "Flat")
        case ...2: return (3, "FortyFiveUp")
        case ...3.5: return (2, "SingleUp")
        default: return (1, "DoubleUp")
        }
    }

    /// The change between the two newest points in mg/dL. Nil when the iPhone's own trend counts. In the automatic handoff
    /// that is so when both points come from the iPhone, because older Watch points stay in the chart for hours.
    static func newestChange(in points: [(date: Date, value: Double, fromWatch: Bool)], ignoresPhoneTrend: Bool,
                             isAutomatic: Bool) -> (delta: Double, perMinute: Double)? {
        guard points.count > 1, ignoresPhoneTrend || points.prefix(isAutomatic ? 2 : points.count).contains(where: \.fromWatch) else { return nil }
        let minutes = points[0].date.timeIntervalSince(points[1].date) / 60
        let delta = points[0].value - points[1].value
        return (delta, minutes > 0 ? delta / minutes : 0)
    }
}

/// Reading freshness is shared by both status banners. Communication alone cannot reset it.
enum DirectWatchReadingStatus: Equatable {
    case off, phoneCollecting, paused, suspended, connecting, waiting, current, delayed, overdue

    init(isConfigured: Bool, isSuspended: Bool, latestReadingAt: Date?, now: Date, isPaused: Bool = false,
         resumedAt: Date? = nil, lastConnectedAt: Date? = nil) {
        if !isConfigured { self = .off }
        else if isPaused { self = .paused }
        else if isSuspended { self = .suspended }
        else if let resumedAt, lastConnectedAt.map({ $0 < resumedAt }) ?? true { self = .connecting }
        else if let latestReadingAt {
            self = Self(age: now.timeIntervalSince(latestReadingAt))
        } else { self = .waiting }
    }

    init(singleLinkConnection: DirectWatchSingleLinkConnection?, latestReadingAt: Date?, now: Date) {
        if let latestReadingAt {
            self = Self(age: now.timeIntervalSince(latestReadingAt))
        } else {
            self = singleLinkConnection?.state.isWaiting == true ? .connecting : .waiting
        }
    }

    /// Also used for elapsed connection/session intervals, without manufacturing a reading date.
    init(age: TimeInterval) {
        if age > ConstantsDirectWatch.readingOverdueAfter { self = .overdue }
        else if age > ConstantsDirectWatch.readingDelayedAfter { self = .delayed }
        else { self = .current }
    }

    var title: String {
        switch self {
        case .connecting: TextsDirectWatch.connecting
        case .paused: TextsDirectWatch.pausedShort
        case .off: TextsDirectWatch.noConnection
        case .phoneCollecting: TextsDirectWatch.phoneOwnsCollection
        case .suspended: TextsDirectWatch.suspended
        case .waiting: TextsDirectWatch.waiting
        case .current: TextsDirectWatch.collecting
        case .delayed: TextsDirectWatch.delayed
        case .overdue: TextsDirectWatch.overdue
        }
    }
}

extension DirectWatchSettings {
    /// Keeps a damaged file under another name, so that a new one can start. Returns false when that isn't possible now.
    static func setAside(_ url: URL) -> Bool {
        let damaged = url.appendingPathExtension("damaged")
        try? FileManager.default.removeItem(at: damaged)
        return (try? FileManager.default.moveItem(at: url, to: damaged)) != nil
    }
}

/// A file that is only written after it was read. Reading can fail for a moment, for example before the first unlock after a
/// restart, and what is in it must not be replaced with an empty state.
struct DirectWatchArchive<Contents: Codable> {
    let url: URL
    private(set) var isRead = false
    /// The file was read but makes no sense. It never will, so it is set aside, and the state starts from nothing.
    private(set) var wasDamaged = false
    var damagedURL: URL { url.appendingPathExtension("damaged") }

    enum Failure: Error { case notRead }

    init(url: URL) { self.url = url }

    /// Nil when nothing was saved. After an error it can be tried again.
    mutating func read() throws -> Contents? {
        let contents: Contents?
        do { contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { contents = nil }
        catch is DecodingError {
            // Without a copy the file isn't replaced, and this is tried again.
            try Data(contentsOf: url).write(to: damagedURL, options: .atomic)
            contents = nil
            wasDamaged = true
        }
        isRead = true
        return contents
    }

    func write(_ contents: @autoclosure () -> Contents) throws {
        guard isRead else { throw Failure.notRead }
        try DirectWatchSettings.writeJSONAtomically(contents(), to: url)
    }
}
