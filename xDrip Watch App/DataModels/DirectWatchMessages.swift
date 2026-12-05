import Foundation

enum DirectWatchMessages {
    enum GrantRequest {
        enum Settings {
            struct Alerts: Codable, Equatable {
                let isMgDl: Bool
                let urgentLowSchedule: [DirectWatchAlertEntry]?
                let lowSchedule: [DirectWatchAlertEntry]?

                var isValid: Bool {
                    (urgentLowSchedule?.allSatisfy(\.isValid) ?? true) && (lowSchedule?.allSatisfy(\.isValid) ?? true)
                }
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
}

private extension DirectWatchPolicyControls.Standby.ID {
    var isValidForWire: Bool {
        revision.isFinite && revision > 0
            && !binding.watchID.isEmpty && !binding.deviceID.isEmpty
            && !binding.sensorSessionID.isEmpty
    }
}
