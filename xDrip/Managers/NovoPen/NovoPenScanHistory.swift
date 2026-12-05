//
//  NovoPenScanHistory.swift
//  xdrip
//
//  Created by Paul Plant on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation

struct NovoPenScanRecord: Codable, Identifiable {
    enum Status: String, Codable {
        case completed, partial, failed, cancelled

        var title: String {
            switch self {
            case .completed: Texts_NovoPen.scanCompleted
            case .partial: Texts_NovoPen.scanPartial
            case .failed: Texts_NovoPen.scanFailed
            case .cancelled: Texts_NovoPen.scanCancelled
            }
        }
    }

    var id = UUID()
    let serial: String
    let scannedAt: Date
    let status: Status
    var diagnostic: NovoPenScanDiagnostic?
    var transferResponse: UInt16?
    var apduStatus: UInt16?
    var validEntries = 0
    var invalidEntries = 0
    var outcome: NovoPenDoseImporter.Outcome?
}

struct NovoPenScanHistory {
    static let storageKey = "novoPenRecentScans"
    private static let maximumScansPerPen = 20
    private static let maximumScans = 100

    var defaults = UserDefaults.standard

    func scans(for serial: String) -> [NovoPenScanRecord] {
        records.filter { $0.serial == serial }
    }

    @MainActor
    func append(_ scan: NovoPenScanRecord) {
        var kept = [scan] + records
        let overflow = kept.filter { $0.serial == scan.serial }.dropFirst(Self.maximumScansPerPen)
        let expiredIDs = Set(overflow.map(\.id))
        kept.removeAll { expiredIDs.contains($0.id) }
        save(Array(kept.prefix(Self.maximumScans)))
    }

    @MainActor
    func clear(for serial: String) {
        save(records.filter { $0.serial != serial })
    }

    private var records: [NovoPenScanRecord] {
        guard let data = defaults.data(forKey: Self.storageKey) else { return [] }
        return (try? JSONDecoder().decode([NovoPenScanRecord].self, from: data)) ?? []
    }

    private func save(_ records: [NovoPenScanRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

extension NovoPenScanDiagnostic {
    var title: String {
        switch self {
        case .emptyLog: Texts_NovoPen.emptyLog
        case .transferRefused: Texts_NovoPen.transferRefused
        case .incompleteReport: Texts_NovoPen.incompleteReport
        case .connectionInterrupted: Texts_NovoPen.connectionInterrupted
        case .unsupportedFormat: Texts_NovoPen.unsupportedFormat
        case .wrongPen: Texts_NovoPen.wrongPen
        case .notAPen: Texts_NovoPen.notAPen
        case .timedOut: Texts_NovoPen.scanTimedOut
        case .readFailed: Texts_NovoPen.readFailed
        case .importFailed: Texts_NovoPen.importFailed
        }
    }
}
