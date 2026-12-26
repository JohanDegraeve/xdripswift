//
//  DirectWatchMessages.swift
//  xDrip4iOS Watch app
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Encodes WatchConnectivity messages for collection settings, handoffs, telemetry and reading acknowledgement.

import Foundation

struct DirectWatchSingleLinkConnection: Codable, Equatable {
    enum State: String, Codable {
        case waiting, connected, disconnected, unavailable, scanning, reconnecting

        var isWaiting: Bool { self == .waiting || self == .scanning || self == .reconnecting }
        var showsConnectionTimer: Bool { isWaiting || self == .connected }
    }

    var state: State = .waiting
    var lastConnectedAt: Date?
    var scanningObservedAt: Date?
    var connectionTimerStartedAt: Date?
}

enum DirectWatchMessages {
    struct SingleLinkStatus: Codable {
        private static let key = "directWatchSingleLinkStatus"
        private static let maximumBytes = 2048

        let id: DirectWatchPolicyControls.Grant.ID
        let connection: DirectWatchSingleLinkConnection
        let reportedAt: Date

        var payload: [String: Any] {
            guard let data = try? JSONEncoder().encode(self), data.count <= Self.maximumBytes else { return [:] }
            return [Self.key: data]
        }

        static func decode(_ payload: [String: Any], receivedAt: Date) -> Self? {
            guard let data = payload[key] as? Data, data.count <= maximumBytes,
                  let report = try? JSONDecoder().decode(Self.self, from: data),
                  report.id.sequence > 0, report.id.standby.isValidForWire,
                  report.reportedAt.timeIntervalSince1970 > 0, report.reportedAt <= receivedAt else { return nil }
            let timestamps = [
                report.connection.lastConnectedAt, report.connection.scanningObservedAt, report.connection.connectionTimerStartedAt
            ].compactMap { $0 }
            guard timestamps.allSatisfy({ $0.timeIntervalSince1970 > 0 && $0 <= report.reportedAt }),
                  report.connection.scanningObservedAt == nil || report.connection.state == .scanning,
                  report.connection.connectionTimerStartedAt == nil || report.connection.state.showsConnectionTimer else { return nil }
            return report
        }
    }

    struct StandbyRequest {
        typealias Action = DirectWatchSingleLinkPolicy.StandbyAction
        typealias ID = DirectWatchPolicyControls.Standby.ID
        typealias Receipt = DirectWatchPolicyControls.Receipt

        private static let prepareKey = "directWatchStandby"
        private static let removeKey = "directWatchStandbyRemoval"
        private static let maximumBytes = 2048

        let action: Action
        let id: ID
        private let data: Data
        private var key: String { action == .prepare ? Self.prepareKey : Self.removeKey }
        var payload: [String: Any] { [key: data] }

        init(action: Action, id: ID) throws {
            let data = try JSONEncoder().encode(id)
            guard data.count <= Self.maximumBytes else { throw DirectWatchSingleLinkPolicy.StandbyError.unavailable }
            self.action = action
            self.id = id
            self.data = data
        }

        init?(payload: [String: Any]) {
            let prepare = payload[Self.prepareKey]
            let remove = payload[Self.removeKey]
            guard (prepare == nil) != (remove == nil),
                  let data = (prepare ?? remove) as? Data, data.count <= Self.maximumBytes,
                  let id = try? JSONDecoder().decode(ID.self, from: data), id.isValidForWire else { return nil }
            action = prepare != nil ? .prepare : .remove
            self.id = id
            self.data = data
        }

        static func isStandbyPayload(_ payload: [String: Any]) -> Bool {
            payload[prepareKey] != nil || payload[removeKey] != nil
        }

        func receipt(in reply: [String: Any]) -> Receipt? {
            guard let echoed = Self(payload: reply), echoed.action == action, echoed.id == id else { return nil }
            return action == .prepare ? .standbySaved(id) : .standbyRemoved(id)
        }

        /// Preserve the original bytes so a reply confirms the exact request.
        func reply(after receipt: Receipt?) -> [String: Any] {
            let expected: Receipt = action == .prepare ? .standbySaved(id) : .standbyRemoved(id)
            return receipt == expected ? payload : [:]
        }
    }

    struct HandoffRequest {
        private static let key = "directWatchHandoffRequest"
        private static let blockKey = "directWatchHandoffBlock"
        private static let maximumBytes = 2048

        let request: DirectWatchPolicyControls.HandoffRequest
        private let data: Data
        var payload: [String: Any] { [Self.key: data] }

        init(_ request: DirectWatchPolicyControls.HandoffRequest) throws {
            guard request.isValidForWire else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
            let data = try JSONEncoder().encode(request)
            guard data.count <= Self.maximumBytes else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
            self.request = request
            self.data = data
        }

        init?(payload: [String: Any]) {
            guard payload.count == 1, let data = payload[Self.key] as? Data, data.count <= Self.maximumBytes,
                  let request = try? JSONDecoder().decode(DirectWatchPolicyControls.HandoffRequest.self, from: data),
                  request.isValidForWire else { return nil }
            self.request = request
            self.data = data
        }

        static func isHandoffPayload(_ payload: [String: Any]) -> Bool { payload[key] != nil }

        func reply(blockedBy block: DirectWatchPolicyControls.HandoffBlock) -> [String: Any] {
            [Self.key: data, Self.blockKey: block.rawValue]
        }

        /// Both outcomes must carry the original request bytes.
        func result(in reply: [String: Any]) -> (
            echoed: DirectWatchPolicyControls.HandoffRequest?, block: DirectWatchPolicyControls.HandoffBlock?
        ) {
            guard reply[Self.key] as? Data == data else { return (nil, nil) }
            if reply.count == 1 { return (request, nil) }
            guard reply.count == 2, request.direction == .toWatch, let reason = reply[Self.blockKey] as? String,
                  let block = DirectWatchPolicyControls.HandoffBlock(rawValue: reason) else { return (nil, nil) }
            return (nil, block)
        }
    }

    struct GrantRequest {
        enum Action: String, Codable { case ready, start, release, confirmReturn, revoke, settings }
        typealias ID = DirectWatchPolicyControls.Grant.ID
        typealias Receipt = DirectWatchPolicyControls.Receipt

        struct Settings: Codable {
            struct Alerts: Codable, Equatable {
                let isMgDl: Bool
                let urgentLowSchedule: [DirectWatchAlertEntry]?
                let lowSchedule: [DirectWatchAlertEntry]?

                var isValid: Bool {
                    (urgentLowSchedule?.allSatisfy(\.isValid) ?? true) && (lowSchedule?.allSatisfy(\.isValid) ?? true)
                }
            }

            let alerts: Alerts
            let nightscout: DirectWatchNightscoutConfiguration
            let credentials: DirectWatchNightscoutCredentials?
            // Older phone settings omit this field and use normal sync.
            var phoneSyncDisabled: Bool? = nil

            var dexcomShare: DirectWatchDexcomShareConfiguration? = nil
            var dexcomShareCredentials: DirectWatchDexcomShareCredentials? = nil
            // The uploader validates these itself. They must never prevent a handoff.
            var openGluck: DirectWatchOpenGluckConfiguration? = nil
            var openGluckCredentials: DirectWatchOpenGluckCredentials? = nil
            var watchCollectionAdjustment: WatchCollectionAdjustment? = nil

            private var validDexcomShare: Bool {
                guard let dexcomShare else { return dexcomShareCredentials == nil }
                guard dexcomShare.version == DirectWatchDexcomShareConfiguration.version,
                      dexcomShare.revision == nightscout.revision, dexcomShare.returnedGrantID == nil,
                      dexcomShare.enabledSince.timeIntervalSince1970.isFinite else { return false }
                guard dexcomShare.enabled else { return dexcomShareCredentials == nil }
                guard let credentials = dexcomShareCredentials else { return false }
                return !credentials.username.isEmpty && !credentials.password.isEmpty
                    && credentials.username == dexcomShare.username && dexcomShare.serialNumber?.isEmpty == false
            }

            var isValid: Bool {
                alerts.isValid && validDexcomShare && (watchCollectionAdjustment?.isValid ?? true)
                    && nightscout.version == DirectWatchNightscoutConfiguration.version
                    && nightscout.revision.isFinite && nightscout.revision > 0
                    && nightscout.enabledSince.timeIntervalSince1970.isFinite
                    && DirectWatchNightscoutConfiguration.normalizedDestination(nightscout.destination) == nightscout.destination
                    && (!nightscout.enabled || (nightscout.destination != nil &&
                        (credentials?.secretHash?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                         || credentials?.token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)))
            }
        }

        private struct Wire: Codable {
            let action: Action
            let id: ID
            let profile: Data?
            var resumeData: Data? = nil
            var requiresWatchAdjustment: Bool? = nil
            var watchAdjustmentVersion: Int? = nil

            var isValid: Bool {
                id.sequence > 0 && id.standby.isValidForWire
            }

            var isRequest: Bool {
                guard resumeData == nil, watchAdjustmentVersion == nil,
                      requiresWatchAdjustment == nil || action == .start else { return false }
                switch action {
                case .ready, .start: return profile?.isEmpty == false
                case .release, .confirmReturn, .revoke, .settings: return profile == nil
                }
            }
        }

        /// Older Watch builds cannot interpret this as a native Libre profile.
        private struct AdjustedStartProfile: Codable {
            let nativeProfile: Data
        }

        private static let key = "directWatchGrant"
        private static let settingsKey = "directWatchGrantSettings"
        private static let maximumBytes = 4096
        private static let maximumSettingsBytes = 8192
        let action: Action
        let id: ID
        let profile: Data?
        let settings: Settings?
        private let data: Data
        private let settingsData: Data?
        var payload: [String: Any] {
            var payload: [String: Any] = [Self.key: data]
            if let settingsData { payload[Self.settingsKey] = settingsData }
            return payload
        }
        init(action: Action, id: ID, profile: Data? = nil, settings: Settings? = nil) throws {
            let hasAdjustmentSettings = settings?.watchCollectionAdjustment != nil
            let requiresAdjustment = settings?.watchCollectionAdjustment?.adjustments.isEmpty == false
            guard !hasAdjustmentSettings || action == .start else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
            let wireProfile: Data?
            if requiresAdjustment, let profile {
                wireProfile = try JSONEncoder().encode(AdjustedStartProfile(nativeProfile: profile))
            } else {
                wireProfile = profile
            }
            let wire = Wire(action: action, id: id, profile: wireProfile, requiresWatchAdjustment: requiresAdjustment ? true : nil)
            guard wire.isValid, wire.isRequest, (profile?.count ?? 0) <= Self.maximumBytes else {
                throw DirectWatchSingleLinkPolicy.HandoffError.unavailable
            }
            let data = try JSONEncoder().encode(wire)
            guard data.count <= Self.maximumBytes else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
            self.action = action
            self.id = id
            self.profile = profile
            self.settings = settings
            self.data = data
            if (action == .start || action == .settings), let settings, settings.isValid,
               let companion = try? JSONEncoder().encode(settings), companion.count <= Self.maximumSettingsBytes {
                settingsData = companion
            } else {
                guard action != .settings, !hasAdjustmentSettings else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
                settingsData = nil
            }
        }

        init?(payload: [String: Any]) {
            guard let (wire, data) = Self.decode(payload), wire.isRequest else { return nil }
            if payload.count != 1 {
                guard payload.count == 2 else { return nil }
                switch wire.action {
                case .ready:
                    guard let provisioning = payload[DirectWatchLibre3Profile.credentialMessageKey] as? Data,
                          !provisioning.isEmpty, provisioning.count <= DirectWatchLibre3Profile.maximumProvisioningBytes else { return nil }
                case .start, .settings:
                    guard payload[Self.settingsKey] != nil else { return nil }
                case .release, .confirmReturn, .revoke:
                    return nil
                }
            }
            action = wire.action
            id = wire.id
            if wire.requiresWatchAdjustment == true {
                guard let wireProfile = wire.profile,
                      let adjustedProfile = try? JSONDecoder().decode(AdjustedStartProfile.self, from: wireProfile),
                      !adjustedProfile.nativeProfile.isEmpty else { return nil }
                self.profile = adjustedProfile.nativeProfile
            } else {
                self.profile = wire.profile
            }
            self.data = data
            if let companion = payload[Self.settingsKey] as? Data, companion.count <= Self.maximumSettingsBytes,
               let decoded = try? JSONDecoder().decode(Settings.self, from: companion), decoded.isValid {
                settings = decoded
                settingsData = companion
            } else {
                guard wire.action != .settings else { return nil }
                settings = nil
                settingsData = nil
            }
            guard wire.requiresWatchAdjustment != true || settings?.watchCollectionAdjustment != nil,
                  wire.action == .start || settings?.watchCollectionAdjustment == nil else { return nil }
        }

        private static func decode(_ payload: [String: Any]) -> (Wire, Data)? {
            guard let data = payload[Self.key] as? Data, data.count <= Self.maximumBytes,
                  let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.isValid else { return nil }
            return (wire, data)
        }

        static func isGrantPayload(_ payload: [String: Any]) -> Bool { payload[key] != nil }

        func receipt(in reply: [String: Any]) -> Receipt? {
            guard reply.count == 1, let (echoed, _) = Self.decode(reply), echoed.profile == nil,
                  echoed.action == action, echoed.id == id else { return nil }
            return receipt(resumeData: echoed.resumeData)
        }

        func confirmsWatchAdjustmentSupport(in reply: [String: Any]) -> Bool {
            action == .ready && receipt(in: reply) != nil
                && Self.decode(reply)?.0.watchAdjustmentVersion == WatchCollectionAdjustment.version
        }

        func reply(after receipt: Receipt?) -> [String: Any] {
            let resumeData: Data?
            if case .released(_, .watch, let saved)? = receipt { resumeData = saved }
            else { resumeData = nil }
            guard let receipt, receipt == self.receipt(resumeData: resumeData),
                  let data = try? JSONEncoder().encode(Wire(action: action, id: id, profile: nil, resumeData: resumeData,
                                                           watchAdjustmentVersion: action == .ready ? WatchCollectionAdjustment.version : nil))
            else { return [:] }
            return [Self.key: data]
        }

        private func receipt(resumeData: Data?) -> Receipt? {
            switch (action, resumeData) {
            case (.ready, nil): return .ready(id)
            case (.start, nil): return .started(id)
            case (.release, let resumeData?) where !resumeData.isEmpty:
                return .released(id, by: .watch, resumeData: resumeData)
            case (.confirmReturn, nil): return .returnConfirmed(id)
            case (.revoke, nil): return .revoked(id)
            default: return nil
            }
        }
    }

    /// Deliver configuration, control, and reading acknowledgements synchronously, in that order.
    /// Return the normalized payload for the caller's remaining message handling.
    @discardableResult
    static func processInboundPayload(
        _ payload: [String: Any],
        receiveControl: ((DirectWatchCollectionControl) -> Void)? = nil,
        acknowledgeReadings: (([String]) -> Void)? = nil,
        applyConfiguration: (([String: Any], DirectWatchCollectionControl?) -> Void)? = nil
    ) -> [String: Any] {
        let payload = DirectWatchCompatibility.normalized(payload)
        let control = receiveControl != nil || applyConfiguration != nil ? DirectWatchCollectionControl.decode(payload) : nil
        applyConfiguration?(payload, control)

        if let control { receiveControl?(control) }
        if let acknowledgeReadings, let ids = payload["directWatchAcknowledged"] as? [String], !ids.isEmpty {
            acknowledgeReadings(ids)
        }

        return payload
    }
}

private extension DirectWatchPolicyControls.HandoffRequest {
    var isValidForWire: Bool {
        sequence > 0 && standby.isValidForWire && (direction == .toPhone) == (grantGeneration != nil)
    }
}

private extension DirectWatchPolicyControls.Standby.ID {
    var isValidForWire: Bool {
        revision.isFinite && revision > 0
            && !binding.watchID.isEmpty && !binding.deviceID.isEmpty
            && !binding.sensorSessionID.isEmpty
    }
}
