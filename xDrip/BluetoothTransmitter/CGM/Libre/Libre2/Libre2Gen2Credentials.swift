// SPDX-License-Identifier: GPL-3.0-or-later
//
// Swift implementation by Bjørn Inge Berg and LibreTransmitter contributors.
// Adapted from the LibreTransmitter Gen 2 branch at 1d94ab5.
// https://github.com/bjorninge-no-personal/LibreTransmitterLibre2Gen2Experimental
//
// Based on Juggluco's protocol.c, Copyright (C) 2021 Jaap Korthals Altes.
// https://github.com/j-kaltes/Juggluco/blob/81f5968/Common/src/main/cpp/libre2_imp/gen2/protocol.c
// Distributed without warranty. See LICENSE for the GNU General Public License.

import Foundation
import os

/// Shared Gen 2 protocol roots provisioned independently of the sensor's saved pairing.
struct Libre2Gen2RootKeys: Sendable {
    let sensorRoots: [[UInt8]]
    let sessionRoots: [[UInt8]]

    static let rootSlots = 1...2

    func credential(rootSlot: Int) -> Libre2Gen2Credential? {
        guard Self.rootSlots.contains(rootSlot) else { return nil }
        let index = rootSlot - 1
        return Libre2Gen2Credential(authKey: sensorRoots[index], sessionGeneratorKey: sessionRoots[index])
    }

    static func validated(_ data: Data) throws -> Self {
        struct Payload: Decodable {
            let sensorRoots: [String]
            let sessionRoots: [String]
        }

        guard LibreCredentialDownload.matchesDigest(data, Libre2Gen2CredentialStore.digest),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw LibreCredentialDownload.DownloadError.rejected
        }

        let sensorRoots = payload.sensorRoots.compactMap { Data(hexadecimalString: $0).map(Array.init) }
        let sessionRoots = payload.sessionRoots.compactMap { Data(hexadecimalString: $0).map(Array.init) }
        guard payload.sensorRoots.count == rootSlots.count, sensorRoots.count == rootSlots.count,
              payload.sessionRoots.count == rootSlots.count, sessionRoots.count == rootSlots.count,
              (sensorRoots + sessionRoots).allSatisfy({ $0.count == Libre2Gen2.keyLength }) else {
            throw LibreCredentialDownload.DownloadError.rejected
        }
        return Self(sensorRoots: sensorRoots, sessionRoots: sessionRoots)
    }
}

actor Libre2Gen2CredentialStore {
    static let shared = Libre2Gen2CredentialStore()
    static let digest = "ff4cb20f77a1e37346996a6a6b2f059f1a7c3bcebab9aa0acf499c24ed000c5b"

    private static let transaction = "N_77okRUfcI3lHxWJ0B3Zu1f5HMXTdIyl4TlvQ27xD8"
    private static let gateways = ["https://arweave.net/", "https://vilenarios.com/", "https://ardrive.net/"]
        .compactMap { URL(string: $0 + transaction) }
    private static let account = "payload.1"

    private let storage: Libre3CredentialStore
    private var download: Task<Libre2Gen2RootKeys, Error>?

    private static let defaultService = (Bundle.main.bundleIdentifier ?? "xdrip") + ".libre2gen2.roots"

    init(service: String = defaultService) {
        storage = Libre3CredentialStore(service: service)
    }

    func cached() throws -> Libre2Gen2RootKeys? {
        guard let data = try storage.read(Self.account) else { return nil }
        guard let keys = try? Libre2Gen2RootKeys.validated(data) else {
            Self.log("Keychain payload failed validation", failed: true)
            return nil
        }
        return keys
    }

    private static let logger = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCGMLibre2)

    static func log(_ message: String, failed: Bool = false, activity: TroubleshootingCGMActivity? = nil) {
        trace("Libre 2 Gen 2 credentials: %{public}@", log: logger, category: ConstantsLog.categoryCGMLibre2,
              type: failed ? .error : .info,
              troubleshooting: activity.map { .standard(.cgm(source: .libre2Gen2, activity: $0)) }, message)
    }

    // An issue report can be requested before pairing succeeds. Check the actual Keychain item
    // without starting a download or changing the troubleshooting history.
    static func report(service: String = defaultService) -> String {
        do {
            guard let item = try Libre3CredentialStore(service: service).readWithMetadata(account) else { return "not downloaded" }
            guard (try? Libre2Gen2RootKeys.validated(item.data)) != nil else { return "Keychain payload failed validation" }
            let source = LibreCredentialDownload.storedSource(item.label, gateways: gateways)
            let date = item.modified.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
            return "validated in Keychain, source: \(source), saved: \(date)"
        } catch {
            return "Keychain read failed"
        }
    }

    enum Request: String {
        case nfc = "NFC"
        case bluetooth = "Bluetooth"
        case settings = "Settings"
    }

    func ensureAvailable(for request: Request) async throws -> Libre2Gen2RootKeys {
        do {
            if let keys = try cached() {
                Self.log("\(request.rawValue) using validated Keychain credentials without download", activity: .credentialsReady)
                return keys
            }
        } catch {
            Self.log("\(request.rawValue) Keychain read failed", failed: true, activity: .credentialsUnavailable)
            throw error
        }
        if let download {
            Self.log("\(request.rawValue) waiting for current download")
            return try await download.value
        }

        Self.log("\(request.rawValue) no valid credentials in Keychain")
        let work = Task {
            let payload = try await LibreCredentialDownload.payload(from: Self.gateways, family: .libre2Gen2) { data in
                _ = try Libre2Gen2RootKeys.validated(data)
                return data
            }
            let keys = try Libre2Gen2RootKeys.validated(payload.data)
            try storage.write(payload.data, account: Self.account, label: payload.source)
            Self.log("saved to Keychain from \(payload.source)", activity: .credentialsReady)
            return keys
        }
        download = work
        defer { download = nil }
        do {
            return try await work.value
        } catch {
            let reason = error is LibreCredentialDownload.DownloadError ? "no gateway returned valid credentials" : "Keychain write failed"
            Self.log(reason, failed: true, activity: .credentialsUnavailable)
            throw error
        }
    }
}
