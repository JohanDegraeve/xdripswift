//
//  LibreCredentialDownload.swift
//  xdrip
//

import Foundation
import CryptoKit

enum LibreCredentialFamily: String {
    case libre3
    case libre2Gen2

    var fallbackURLKey: String { rawValue + ".credentials.fallbackURL" }

    var title: String {
        switch self {
        case .libre3: return TextsLibre3.localized("Libre 3 Credentials")
        case .libre2Gen2: return String(localized: "Libre 2 Gen 2 Credentials")
        }
    }
}

enum LibreCredentialDownload {
    enum DownloadError: LocalizedError {
        case invalidURL
        case unavailable
        case rejected

        var errorDescription: String? {
            switch self {
            case .invalidURL: return String(localized: "Enter a valid HTTPS download URL.")
            case .unavailable: return String(localized: "Could not download credentials. Check your internet connection and try again.")
            case .rejected: return String(localized: "The downloaded credentials failed validation.")
            }
        }
    }

    private static let maximumPayloadSize = 1_000_000

    static func fallbackURL(_ value: String) throws -> URL? {
        let address = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw DownloadError.invalidURL
        }
        return url
    }

    static func matchesDigest(_ data: Data, _ digest: String) -> Bool {
        data.count <= maximumPayloadSize && Data(SHA256.hash(data: data)).hexEncodedString() == digest
    }

    // Keep the requested gateway rather than a redirect, which may contain a temporary access token.
    // The original URL is used for the request only.
    static func diagnosticSource(_ url: URL, gateway: Int? = nil) -> String {
        let role = gateway.map { "gateway \($0)" } ?? "custom fallback"
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false else { return role }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        guard let address = parts.string else { return role }
        return role + " " + address
    }

    // Older builds saved just the gateway number. A custom URL may have changed since
    // the download, so never substitute the current Settings value for a missing URL.
    static func storedSource(_ label: String?, gateways: [URL]) -> String {
        guard let label else { return "unknown" }
        for (index, url) in gateways.enumerated() {
            let source = diagnosticSource(url, gateway: index + 1)
            if label == "gateway \(index + 1)" || label == source { return source }
        }
        let role = "custom fallback"
        if label == role { return role }
        guard label.hasPrefix(role + " "), let url = URL(string: String(label.dropFirst(role.count + 1))) else { return "unknown" }
        return diagnosticSource(url)
    }

    static func payload(from builtInURLs: [URL], family: LibreCredentialFamily, defaults: UserDefaults = .standard,
                        validate: (Data) throws -> Data) async throws -> (data: Data, source: String) {
        let custom = defaults.string(forKey: family.fallbackURLKey) ?? ""
        let urls = builtInURLs + ((try? fallbackURL(custom)).map { [$0] } ?? [])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = family == .libre3 ? 30 : 10
        configuration.timeoutIntervalForResource = family == .libre3 ? 60 : 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var rejected = false
        for (index, url) in urls.enumerated() {
            let source = diagnosticSource(url, gateway: index < builtInURLs.count ? index + 1 : nil)
            func report(_ message: String, failed: Bool = false) {
                switch family {
                case .libre2Gen2:
                    Libre2Gen2CredentialStore.log("\(source) \(message)", failed: failed)
                case .libre3:
                    Libre3Log.detail("Libre 3 credentials: \(source) \(message)", type: failed ? .error : .info)
                }
            }
            try Task.checkCancellation()
            do {
                report("download started")
                let (data, response) = try await session.data(from: url)
                guard let response = response as? HTTPURLResponse,
                      response.url?.scheme?.lowercased() == "https" else {
                    report("invalid response", failed: true)
                    continue
                }
                guard response.statusCode == 200 else {
                    report("HTTP \(response.statusCode)", failed: true)
                    continue
                }
                if data.count <= maximumPayloadSize, let validated = try? validate(data) {
                    report("SHA-256 and payload validated")
                    return (validated, source)
                }
                report("payload rejected", failed: true)
                rejected = true
            } catch {
                try Task.checkCancellation()
                report("download failed (code \((error as NSError).code))", failed: true)
            }
        }
        throw rejected ? DownloadError.rejected : DownloadError.unavailable
    }
}
