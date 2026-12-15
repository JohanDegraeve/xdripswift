//
//  LibreCredentialDownload.swift
//  xdrip
//

import Foundation
import CryptoKit

enum LibreCredentialFamily: String {
    case libre3

    var fallbackURLKey: String { rawValue + ".credentials.fallbackURL" }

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

    static func payload(from builtInURLs: [URL], family: LibreCredentialFamily, defaults: UserDefaults = .standard,
                        validate: (Data) throws -> Data) async throws -> Data {
        let custom = defaults.string(forKey: family.fallbackURLKey) ?? ""
        let urls = builtInURLs + ((try? fallbackURL(custom)).map { [$0] } ?? [])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var rejected = false
        for url in urls {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(from: url)
                guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                      response.url?.scheme?.lowercased() == "https" else { continue }
                if data.count <= maximumPayloadSize, let validated = try? validate(data) { return validated }
                rejected = true
            } catch {
                try Task.checkCancellation()
            }
        }
        throw rejected ? DownloadError.rejected : DownloadError.unavailable
    }
}
