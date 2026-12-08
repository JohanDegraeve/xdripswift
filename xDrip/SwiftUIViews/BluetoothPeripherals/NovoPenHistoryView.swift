//
//  NovoPenHistoryView.swift
//  xdrip
//
//  Created by Paul Plant on 3/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

struct NovoPenRecentScansView: View {
    let serial: String
    private let history = NovoPenScanHistory()
    @State private var scans: [NovoPenScanRecord] = []
    @State private var confirmClear = false

    var body: some View {
        List {
            if scans.isEmpty {
                Text(Texts_NovoPen.noRecentScans)
                    .foregroundStyle(.secondary)
            }
            ForEach(scans) { scan in
                NavigationLink {
                    NovoPenScanDetailView(scan: scan)
                } label: {
                    HStack {
                        Text(scan.scannedAt.toStringInUserLocale(timeStyle: .medium, dateStyle: .medium))
                            .foregroundStyle(ConstantsAppColors.rowTitleText)
                        Spacer()
                        scan.status.symbol
                    }
                }
                .accessibilityValue(scan.status.title)
            }
        }
        .onAppear { scans = history.scans(for: serial) }
        .navigationTitle(Texts_NovoPen.recentScans)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !scans.isEmpty {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(Texts_NovoPen.clearScans)
                    .tint(ConstantsAppColors.toolbarDestructiveAction)
                }
            }
        }
        .confirmationDialog(Texts_NovoPen.clearScans, isPresented: $confirmClear, titleVisibility: .visible) {
            Button(Texts_NovoPen.clearScans, role: .destructive) {
                history.clear(for: serial)
                scans = []
            }
        } message: {
            Text(Texts_NovoPen.clearScansMessage)
        }
    }
}

private struct NovoPenScanDetailView: View {
    let scan: NovoPenScanRecord

    private var hasEntryCounts: Bool { scan.outcome != nil || scan.validEntries > 0 || scan.invalidEntries > 0 }

    var body: some View {
        List {
            Section {
                LabeledContent(Texts_NovoPen.scanDate) {
                    Text(scan.scannedAt.toStringInUserLocale(timeStyle: .medium, dateStyle: .medium))
                }
                LabeledContent(Texts_NovoPen.scanStatus) {
                    HStack {
                        Text(scan.status.title)
                        scan.status.symbol
                    }
                    .foregroundStyle(ConstantsAppColors.rowDetailText)
                }
                if let diagnostic = scan.diagnostic {
                    Text(diagnostic.title)
                }
            }
            if hasEntryCounts {
                Section(Texts_NovoPen.scanEntries) {
                    count(Texts_NovoPen.validEntries, scan.validEntries)
                    count(Texts_NovoPen.importedDoses, scan.outcome?.created)
                    count(Texts_NovoPen.purgeShotsIgnored, scan.outcome?.purgeShotsIgnored)
                }
            }
            if hasEntryCounts || scan.transferResponse != nil || scan.apduStatus != nil {
                Section {
                    if hasEntryCounts {
                        count(Texts_NovoPen.invalidEntries, scan.invalidEntries)
                        count(Texts_NovoPen.alreadyRecorded, scan.outcome?.alreadyRecorded)
                        count(Texts_NovoPen.outsideImportWindow, scan.outcome?.outsideImportWindow)
                    }
                    if let response = scan.transferResponse {
                        LabeledContent(Texts_NovoPen.transferResponse, value: String(response))
                    }
                    if let status = scan.apduStatus {
                        LabeledContent(Texts_NovoPen.tagStatusWord, value: String(format: "0x%04X", status))
                    }
                }
            }
        }
        .navigationTitle(Texts_NovoPen.scanDetails)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func count(_ title: String, _ amount: Int?) -> some View {
        LabeledContent(title, value: amount?.formatted() ?? Texts_Common.unknown)
    }
}

private extension NovoPenScanRecord.Status {
    var symbol: some View {
        Image(systemName: icon)
            .foregroundStyle(iconColour)
            .accessibilityHidden(true)
    }

    private var icon: String {
        switch self {
        case .completed: "checkmark.circle"
        case .partial: "exclamationmark.triangle"
        case .failed: "xmark.circle"
        case .cancelled: "minus.circle"
        }
    }

    private var iconColour: Color {
        switch self {
        case .completed: ConstantsAppColors.normal
        case .partial: ConstantsAppColors.caution
        case .failed: ConstantsAppColors.urgent
        case .cancelled: ConstantsAppColors.rowDetailText
        }
    }
}
