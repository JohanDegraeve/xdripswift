import Foundation

struct DirectWatchTestLocation: Codable, Equatable, Sendable {
    enum Accuracy: Int, CaseIterable, Codable, Sendable {
        case threeKilometers = 3000
        case kilometer = 1000
        case hundredMeters = 100

        var title: String {
            let distance = self == .hundredMeters
                ? Measurement(value: Double(rawValue), unit: UnitLength.meters)
                : Measurement(value: Double(rawValue) / 1000, unit: UnitLength.kilometers)
            return distance.formatted(.measurement(width: .abbreviated, usage: .asProvided))
        }
    }

    var enabled = false
    var accuracy: Accuracy = .threeKilometers

    struct Status: Codable, Equatable, Sendable {
        enum Phase: String, Codable, Sendable {
            case off, waitingForCollection, openWatch, permissionRequired, permissionDenied, starting, receiving, unavailable
        }

        let settings: DirectWatchTestLocation
        let phase: Phase
        let approximate: Bool
    }

    struct Report: Codable {
        private static let key = "directWatchTestLocationStatus"
        let scope: DirectWatchTestRequest.Scope
        let status: Status
        let observedAt: Date
        let lastUpdateReceivedAt: Date?

        init(scope: DirectWatchTestRequest.Scope, status: Status, observedAt: Date = .now, lastUpdateReceivedAt: Date? = nil) {
            self.scope = scope
            self.status = status
            self.observedAt = observedAt
            self.lastUpdateReceivedAt = lastUpdateReceivedAt
        }

        var payload: [String: Any] { DirectWatchTestingPayload.encode(self, key: Self.key) }

        init?(payload: [String: Any], now: Date = .now) {
            guard let report = DirectWatchTestingPayload.decode(Self.self, from: payload, key: Self.key),
                  report.isFresh(at: now)
            else { return nil }
            self = report
        }

        func isFresh(at now: Date = .now) -> Bool {
            DirectWatchTestingPayload.isFresh(observedAt, now: now, maximumAge: DirectWatchCollectionPolicy.phoneLinkTimeout)
        }
    }
}

struct DirectWatchTestRequest: Codable {
    private static let key = "directWatchTestRequest"
    private static let replyKey = "directWatchTestReply"
    // Both peers independently validate this live command against their own clock.
    private static let clockSkew: TimeInterval = 5

    enum Scope: Codable, Equatable {
        case singleLink(DirectWatchPolicyControls.Grant.ID)
        case dualLink(connection: DirectWatchConnectionIdentity, sensorStart: Date, controlID: String?)
    }

    enum DiscoveryConnectTimeout: Int, CaseIterable, Codable, Sendable {
        case fiveSeconds = 5
        case thirtySeconds = 30
        case twoMinutes = 120

        static let standard: Self = .fiveSeconds
    }

    enum Action: Codable {
        case setLocation(DirectWatchTestLocation)
        case setBLEProbe(UUID?)
        case readDiscoveryConnectTimeout
        case setDiscoveryConnectTimeout(DiscoveryConnectTimeout)
    }

    let id: UUID
    let scope: Scope
    let action: Action
    let sentAt: Date

    init(scope: Scope, action: Action, now: Date = .now) {
        id = UUID()
        self.scope = scope
        self.action = action
        sentAt = now
    }

    var payload: [String: Any] { DirectWatchTestingPayload.encode(self, key: Self.key) }

    init?(payload: [String: Any]) {
        guard payload.count == 1,
              let request = DirectWatchTestingPayload.decode(Self.self, from: payload, key: Self.key), request.isFresh()
        else { return nil }
        self = request
    }

    static func isTestPayload(_ payload: [String: Any]) -> Bool { payload[key] != nil }

    func isFresh(at now: Date = .now) -> Bool {
        DirectWatchTestingPayload.isFresh(sentAt, now: now, maximumAge: DirectWatchCollectionPolicy.liveSyncReplyTimeout,
                                          clockSkew: Self.clockSkew)
    }

    struct Reply: Codable {
        enum Result: String, Codable {
            case locationUpdated, openWatch, unavailable
            case bleProbeUpdated
            case discoveryConnectTimeout
        }

        let id: UUID
        let result: Result
        let report: DirectWatchTestLocation.Report
        let discoveryConnectTimeout: DiscoveryConnectTimeout?
    }

    func reply(
        result: Reply.Result, report: DirectWatchTestLocation.Report, discoveryConnectTimeout: DiscoveryConnectTimeout? = nil
    ) -> [String: Any] {
        let reply = Reply(id: id, result: result, report: report, discoveryConnectTimeout: discoveryConnectTimeout)
        guard report.scope == scope, accepts(reply) else { return [:] }
        return DirectWatchTestingPayload.encode(reply, key: Self.replyKey)
    }

    func reply(in payload: [String: Any]) -> Reply? {
        guard isFresh(), payload.count == 1,
              let reply = DirectWatchTestingPayload.decode(Reply.self, from: payload, key: Self.replyKey),
              reply.id == id, reply.report.scope == scope, reply.report.isFresh(),
              accepts(reply) else { return nil }
        return reply
    }

    private func accepts(_ reply: Reply) -> Bool {
        switch (action, reply.result) {
        case (.setLocation(let settings), .locationUpdated):
            return settings == reply.report.status.settings && reply.discoveryConnectTimeout == nil
        case (.setBLEProbe(_), .bleProbeUpdated), (.setBLEProbe(.some(_)), .openWatch), (_, .unavailable):
            return reply.discoveryConnectTimeout == nil
        case (.readDiscoveryConnectTimeout, .discoveryConnectTimeout):
            return reply.discoveryConnectTimeout != nil
        case (.setDiscoveryConnectTimeout(let timeout), .discoveryConnectTimeout):
            return reply.discoveryConnectTimeout == timeout
        default:
            return false
        }
    }
}

private enum DirectWatchTestingPayload {
    private static let maximumBytes = 4096

    static func encode(_ value: some Encodable, key: String) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value), data.count <= maximumBytes else { return [:] }
        return [key: data]
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from payload: [String: Any], key: String) -> Value? {
        guard let data = payload[key] as? Data, data.count <= maximumBytes else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func isFresh(_ date: Date, now: Date, maximumAge: TimeInterval, clockSkew: TimeInterval = 0) -> Bool {
        (-clockSkew...maximumAge).contains(now.timeIntervalSince(date))
    }
}
