//
//  DirectWatchOpenGluck.swift
//  xdripswift
//
//  OpenGlück settings and record selection shared by the iPhone and the Watch.
//

import Foundation

/// Configuration sent to the Watch over the existing setup channel. The token is carried separately
/// and written to the Watch Keychain.
struct DirectWatchOpenGluckConfiguration: Codable, Equatable, Sendable {
    static let version = 1
    let version: Int
    let revision: Double
    let enabled: Bool
    /// Host as returned by normalizedHostname. An http:// prefix is kept, anything else uses https.
    let hostname: String?
    /// When off, only instant glucose records are sent, as the iPhone does.
    let uploadsGlucoseRecords: Bool
    /// The iPhone's device ID. The server matches readings per device, so both must use the same one.
    let deviceID: String
    let enabledSince: Date

    /// Cleans up what the user typed: `https://` and trailing slashes are optional.
    /// - returns: nil if this can't be a server
    static func normalizedHostname(_ value: String?) -> String? {
        guard var host = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let scheme = host.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) {
            let isPlain = host[scheme].lowercased() == "http://"
            host = (isPlain ? "http://" : "") + host[scheme.upperBound...]
        }
        while host.hasSuffix("/") { host.removeLast() }
        guard host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URLComponents(string: origin(for: host)), url.host?.isEmpty == false, url.url != nil,
              url.user == nil, url.query == nil, url.fragment == nil, !url.path.contains("//") else { return nil }
        return host
    }

    static func normalizedToken(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).toNilIfLength0()
    }

    /// Same rule as OpenGluckClient, so the iPhone and the Watch reach the same server.
    static func origin(for hostname: String) -> String {
        hostname.hasPrefix("http://") ? hostname : "https://\(hostname)"
    }
}

/// A low that the user logged in OpenGlück silences the low alerts of the iPhone and the Watch for a while.
enum OpenGluckLoggedLow {
    static let silencesFor: TimeInterval = 30 * 60

    static func covers(_ date: Date, in lows: [Date]) -> Bool {
        lows.contains { date >= $0 && date <= $0.addingTimeInterval(silencesFor) }
    }
}

struct DirectWatchOpenGluckCredentials: Codable, Equatable, Sendable {
    let token: String
}

/// Chooses which readings are `historic` and which are `scan` records.
///
/// The server identifies a record by its exact timestamp. The iPhone and the Watch must therefore pick
/// the same readings, so that the iPhone's post-processed values replace those sent by the Watch.
enum OpenGluckRecordSelection {
    static let modelName = "xdripswift"
    static let realTimeInterval = 60
    /// The first reading of each slot is a historic record.
    static let slotDuration: TimeInterval = 5 * 60
    /// Two readings of a five-minute sensor can fall in the same slot, 10:00:01 and 10:04:59 for example.
    /// A reading this long after the previous one is a historic record as well.
    static let maximumGap: TimeInterval = 4 * 60
    /// Readings more recent than this are scans.
    static let historicAge: TimeInterval = 20 * 60
    /// One-minute sensors do not deliver exactly every 60 seconds. Only drop readings that can't be
    /// a separate minute.
    static let minimumInterval: TimeInterval = 30

    /// Slots are aligned on the clock, so they don't depend on which readings are loaded.
    static func slotStart(of date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / slotDuration).rounded(.down) * slotDuration)
    }

    /// Sorts the readings, oldest first, and removes near-duplicates.
    static func distinct<Reading>(_ readings: [Reading], timeStamp: (Reading) -> Date) -> [Reading] {
        var latest: Date?
        return readings.sorted { timeStamp($0) < timeStamp($1) }.filter { reading in
            if let latest, timeStamp(reading).timeIntervalSince(latest) < minimumInterval { return false }
            latest = timeStamp(reading)
            return true
        }
    }

    static func split<Reading>(_ readings: [Reading], now: Date, timeStamp: (Reading) -> Date)
        -> (historics: [Reading], scans: [Reading]) {
        let tipoff = now.addingTimeInterval(-historicAge)
        let readings = distinct(readings, timeStamp: timeStamp)
        var usedSlots: Set<Date> = []
        var previous: Date?
        let historics = readings.filter { reading in
            let date = timeStamp(reading)
            guard date <= tipoff else { return false }
            defer { previous = date }
            let isFirstOfSlot = usedSlots.insert(slotStart(of: date)).inserted
            return isFirstOfSlot || previous.map { date.timeIntervalSince($0) > maximumGap } == true
        }
        let latestHistoric = historics.last.map(timeStamp) ?? tipoff
        return (historics, readings.filter { timeStamp($0) > latestHistoric })
    }
}
