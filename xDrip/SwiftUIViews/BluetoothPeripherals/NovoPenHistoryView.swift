//
//  NovoPenHistoryView.swift
//  xdrip
//
//  Created by Paul Plant on 3/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CoreData
import SwiftUI

struct NovoPenImportedDosesView: View {
    private let coreDataManager: CoreDataManager
    @FetchRequest private var doses: FetchedResults<TreatmentEntry>
    @State private var editing: TreatmentEditorState?
    @State private var pendingDeletion: TreatmentSnapshot?
    @State private var deletionFailed = false

    init(serial: String, coreDataManager: CoreDataManager) {
        self.coreDataManager = coreDataManager
        _doses = FetchRequest(fetchRequest: NovoPenDoseImporter.importedDosesRequest(for: serial))
    }

    var body: some View {
        List {
            if doses.isEmpty {
                Text(Texts_NovoPen.noImportedDoses)
                    .foregroundStyle(.secondary)
            }
            ForEach(doses, id: \.objectID) { entry in
                let dose = TreatmentSnapshot(treatmentEntry: entry)
                Button {
                    editing = .edit(dose)
                } label: {
                    HStack {
                        dose.treatmentType.iconView(size: dose.iconSize)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(dose.typeText)
                            Text(dose.date.toStringInUserLocale(timeStyle: .medium, dateStyle: .medium))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if let text = dose.secondaryText ?? dose.notes, !text.isEmpty {
                                Text(text)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let value = dose.valueText, let units = dose.unitText {
                            Text("\(value) \(units)")
                        }
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions(allowsFullSwipe: false) {
                    Button(Texts_Common.delete, role: .destructive) {
                        pendingDeletion = dose
                    }
                }
            }
        }
        .navigationTitle(Texts_NovoPen.importedDoseHistory)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { state in
            TreatmentEditorContainerView(coreDataManager: coreDataManager, editorState: state, onSave: {
                UserDefaults.standard.nightscoutTreatmentsUpdateCounter += 1
                editing = nil
            }, onCancel: { editing = nil })
        }
        .confirmationDialog(Texts_TreatmentsView.deleteTreatment, isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingDeletion) { dose in
            Button(Texts_Common.delete, role: .destructive) { delete(dose) }
        } message: { _ in
            Text(Texts_NovoPen.deleteImportedDoseMessage)
        }
        .alert(Texts_NovoPen.doseDeletionFailed, isPresented: $deletionFailed) {
            Button(Texts_Common.Ok, role: .cancel) {}
        }
    }

    private func delete(_ dose: TreatmentSnapshot) {
        guard let entry = TreatmentEntryAccessor(coreDataManager: coreDataManager).getTreatment(objectID: dose.objectID),
              TreatmentEditorViewModel(coreDataManager: coreDataManager, treatmentToEdit: entry).deleteTreatment() else {
            deletionFailed = true
            return
        }
        UserDefaults.standard.nightscoutTreatmentsUpdateCounter += 1
    }
}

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
                }
                if let diagnostic = scan.diagnostic {
                    Text(diagnostic.title)
                }
                if let response = scan.transferResponse {
                    LabeledContent(Texts_NovoPen.transferResponse, value: String(response))
                }
                if let status = scan.apduStatus {
                    LabeledContent(Texts_NovoPen.tagStatusWord, value: String(format: "0x%04X", status))
                }
            }
            if scan.outcome != nil || scan.validEntries > 0 || scan.invalidEntries > 0 {
                Section(Texts_NovoPen.scanEntries) {
                    count(Texts_NovoPen.validEntries, scan.validEntries)
                    count(Texts_NovoPen.importedDoseHistory, scan.outcome?.created)
                    count(Texts_NovoPen.possiblePurgeShots, scan.outcome?.possiblePurgeShots)
                }
                Section {
                    count(Texts_NovoPen.invalidEntries, scan.invalidEntries)
                    count(Texts_NovoPen.alreadyRecorded, scan.outcome?.alreadyRecorded)
                    count(Texts_NovoPen.outsideImportWindow, scan.outcome?.outsideImportWindow)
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
        case .completed: "checkmark.circle.fill"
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
