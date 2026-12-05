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
}
