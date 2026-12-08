//
//  NovoPenDeviceViews.swift
//  xdrip
//
//  Created by Paul Plant on 3/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI
import UIKit

private extension NovoPenBodyColour {
    // Display approximations of the finishes shown in the Novo Nordisk product brochure.
    var swatch: Color {
        switch self {
        case .silver: Color(red: 0.56, green: 0.58, blue: 0.60)
        case .darkBlue: Color(red: 0.17, green: 0.33, blue: 0.53)
        case .red: Color(red: 0.77, green: 0.22, blue: 0.32)
        case .lightBlue: Color(red: 0.29, green: 0.69, blue: 0.80)
        }
    }
}

/// A pen finish with separate white and black rings to distinguish it from a status dot.
struct PenColourSwatch: View {
    let colour: NovoPenBodyColour
    var diameter: CGFloat = 14

    var body: some View {
        Circle()
            .fill(colour.swatch)
            .overlay {
                Circle().inset(by: 1).strokeBorder(.black, lineWidth: 1)
            }
            .overlay {
                Circle().strokeBorder(.white, lineWidth: 1)
            }
            .frame(width: diameter, height: diameter)
            .accessibilityHidden(true)
    }
}

struct NovoPenAddView: View {
    let model: NovoPenModel
    let devices: NovoPenDevicesModel
    let onAdded: (String) -> Void

    @State private var selectedColour: NovoPenBodyColour?
    @State private var selectedKind: NovoPenPenKind?
    @State private var insulinName = ""
    @State private var isScanning = false
    @State private var message: String?

    private var canScan: Bool {
        selectedColour != nil && selectedKind != nil && NovoPenRegistration.normalizedInsulinName(insulinName) != nil && !isScanning
    }

    var body: some View {
        Form {
            NovoPenColourSection(model: model, selection: $selectedColour)
                .disabled(isScanning)
            Section {
                NovoPenKindPickerRow(selection: $selectedKind)
            }
            .disabled(isScanning)
            Section {
                NovoPenInsulinRow(name: $insulinName)
            } footer: {
                if canScan {
                    Text(Texts_NovoPen.addPenScanInstructions)
                }
            }
            .disabled(isScanning)
        }
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(action: scan) {
                    if isScanning {
                        ProgressView()
                    } else {
                        Image(systemName: "wave.3.forward.circle")
                    }
                }
                .accessibilityLabel(Texts_NovoPen.scanPen)
                .tint(ConstantsAppColors.toolbarAction)
                .disabled(!canScan)
            }
        }
        .navigationBarBackButtonHidden(isScanning)
        .alert(Texts_NovoPen.scanResultTitle, isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private func scan() {
        guard let selectedKind, let selectedColour, canScan else { return }
        isScanning = true
        Task {
            defer { isScanning = false }
            do {
                if let serial = try await devices.addPen(as: selectedKind, model: model, colour: selectedColour, insulinName: insulinName) {
                    onAdded(serial)
                } else {
                    message = Texts_NovoPen.penAlreadyAdded
                }
            } catch {
                // CoreNFC handles scan errors. Keep the selection for a retry.
            }
        }
    }
}

struct NovoPenImportScanView: View {
    private let review: NovoPenScanModel.Review
    private let onImport: (Set<String>) -> Bool
    private let timestampSamples: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs: Set<String>
    @State private var importFailed = false
    @ScaledMetric(relativeTo: .caption) private var columnWidth: CGFloat = 56

    init(review: NovoPenScanModel.Review, onImport: @escaping (Set<String>) -> Bool) {
        self.review = review
        self.onImport = onImport
        // Reserve room for two-digit hours and either localized day period.
        let calendar = Calendar.current
        timestampSamples = [11, 23].compactMap { hour in
            calendar.date(bySettingHour: hour, minute: 59, second: 59, of: review.scannedAt)?
                .formatted(.dateTime.hour().minute().second())
        }
        _selectedIDs = State(initialValue: Set(review.entries.filter(\.suggestedImport).map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                if importFailed {
                    Text(Texts_NovoPen.importFailed)
                        .foregroundStyle(ConstantsAppColors.urgent)
                }
                let calendar = Calendar.current
                let days = Dictionary(grouping: review.entries) { calendar.startOfDay(for: $0.dose.date) }
                ForEach(days.keys.sorted(by: >), id: \.self) { day in
                    Section {
                        ForEach(days[day] ?? []) { entry in
                            doseRow(entry)
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
                    } header: {
                        Text(day.formatted(.dateTime.weekday(.wide).year().month(.twoDigits).day(.twoDigits)))
                            .textCase(nil)
                    }
                }
            }
            .navigationTitle(review.pen.kind == .bolus ? Texts_NovoPen.importBolus : Texts_NovoPen.importBasal)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Texts_Common.Cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(Texts_NovoPen.importAction) {
                        importFailed = !onImport(selectedIDs)
                    }
                    .tint(ConstantsAppColors.toolbarAction)
                    .disabled(importFailed)
                }
            }
        }
    }

    private func doseRow(_ entry: NovoPenDoseImporter.ReviewEntry) -> some View {
        let isDose = selectedIDs.contains(entry.id)
        return HStack(spacing: 0) {
            HStack(spacing: 24) {
                ZStack(alignment: .leading) {
                    ForEach(timestampSamples, id: \.self) { sample in
                        Text(sample)
                            .hidden()
                            .accessibilityHidden(true)
                    }
                    Text(entry.dose.date.formatted(.dateTime.hour().minute().second()))
                        .foregroundStyle(isDose ? ConstantsAppColors.secondaryText : ConstantsAppColors.tertiaryText)
                }
                .monospacedDigit()

                HStack(spacing: 8) {
                    review.pen.kind.treatmentType.iconView()
                        .opacity(isDose ? 1 : 0)
                        .accessibilityHidden(true)
                    HStack(spacing: 4) {
                        Text(entry.dose.units.formatted())
                            .foregroundStyle(isDose ? ConstantsAppColors.primaryText : ConstantsAppColors.tertiaryText)
                        Text(Texts_TreatmentsView.insulinUnit)
                            .foregroundStyle(isDose ? ConstantsAppColors.secondaryText : ConstantsAppColors.tertiaryText)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button {
                if isDose {
                    selectedIDs.remove(entry.id)
                } else {
                    selectedIDs.insert(entry.id)
                }
            } label: {
                Image(systemName: isDose ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isDose ? Color.green : Color.secondary)
                    .frame(width: columnWidth, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(review.pen.kind.title)
            .accessibilityValue(isDose ? Texts_Common.yes : Texts_NovoPen.purgeShot)
            .accessibilityAddTraits(isDose ? .isSelected : [])
        }
    }
}

struct NovoPenResultAlert: ViewModifier {
    @ObservedObject var scan: NovoPenScanModel
    @AccessibilityFocusState private var titleFocused: Bool

    func body(content: Content) -> some View {
        content
            .disabled(scan.isShowingResult)
            .accessibilityHidden(scan.isShowingResult)
            .overlay {
                if let message = scan.resultMessage {
                    ZStack {
                        Color.black.opacity(0.45)
                            .ignoresSafeArea()
                            .accessibilityHidden(true)
                        ViewThatFits(in: .vertical) {
                            panel(message: message)
                            ScrollView { panel(message: message) }
                        }
                        .frame(maxWidth: 340)
                        .padding(24)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape) { scan.isShowingResult = false }
                        .onAppear { titleFocused = true }
                    }
                }
            }
    }

    private func panel(message: String) -> some View {
        VStack(spacing: 16) {
            Text(scan.resultTitle)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            Text(message)
                .font(.subheadline)
            VStack(spacing: 8) {
                if scan.proposal != nil {
                    action(Texts_NovoPen.manualReview) { scan.reviewProposal() }
                    action(Texts_Common.Ok) { scan.confirmProposal() }
                } else {
                    action(Texts_Common.Ok) { scan.isShowingResult = false }
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }

    private func action(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(red: 0.03, green: 0.34, blue: 0.74))
    }
}

struct NovoPenDetailView: View {
    let serial: String
    let close: () -> Void

    @ObservedObject private var devices: NovoPenDevicesModel
    @StateObject private var scan: NovoPenScanModel
    @State private var selectedKind: NovoPenPenKind?
    @State private var editedInsulinName: String?
    @State private var editedImportMode: NovoPenImportMode?
    @State private var editedPurgeLimit: NovoPenPurgeLimit?
    @State private var confirmForget = false

    private let initialPen: NovoPenRegistration
    private var pen: NovoPenRegistration { devices.pens[serial] ?? initialPen }
    private var draft: NovoPenRegistration {
        NovoPenRegistration(kind: selectedKind ?? pen.kind, model: pen.model, colour: pen.colour,
                            insulinName: editedInsulinName ?? pen.insulinName, importMode: editedImportMode ?? pen.importMode,
                            purgeLimit: editedPurgeLimit ?? pen.purgeLimit)
    }
    private var hasUnsavedChanges: Bool { draft != pen }
    private var canSave: Bool { hasUnsavedChanges && draft.insulinName != nil && !scan.isScanning }

    init(serial: String, pen: NovoPenRegistration,
         devices: NovoPenDevicesModel, coreDataManager: CoreDataManager, close: @escaping () -> Void) {
        self.serial = serial
        self.initialPen = pen
        self.devices = devices
        self.close = close
        _scan = StateObject(wrappedValue: NovoPenScanModel(importer: NovoPenDoseImporter(coreDataManager: coreDataManager),
                                                          read: { try await NovoPenScanModel.nfcRead(isKnown: $0) }))
    }

    var body: some View {
        List {
            Section(Texts_NovoPen.penActivity) {
                NavigationLink {
                    NovoPenRecentScansView(serial: serial)
                } label: {
                    Label {
                        Text(Texts_NovoPen.recentScans)
                            .foregroundStyle(ConstantsAppColors.rowTitleText)
                    } icon: {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(ConstantsAppColors.rowDetailText)
                    }
                }
            }

            Section(Texts_NovoPen.penInformation) {
                LabeledContent(Texts_NovoPen.penColour) {
                    if let colour = pen.colour {
                        HStack(spacing: 8) {
                            PenColourSwatch(colour: colour)
                            Text(colour.title)
                        }
                    } else {
                        Text(Texts_Common.unknown)
                    }
                }
                LabeledContent(Texts_NovoPen.serialNumber, value: serial)
            }

            Section {
                NovoPenKindPickerRow(selection: Binding(
                    get: { selectedKind ?? pen.kind },
                    set: { selectedKind = $0 }
                ))
                NovoPenInsulinRow(name: Binding(
                    get: { editedInsulinName ?? pen.insulinName ?? "" },
                    set: { editedInsulinName = $0 }
                ))
                settingsMenu(Texts_NovoPen.importMode, detail: (editedImportMode ?? pen.importMode).title) {
                    Picker(Texts_NovoPen.importMode, selection: Binding(
                        get: { editedImportMode ?? pen.importMode },
                        set: { editedImportMode = $0 }
                    )) {
                        ForEach(NovoPenImportMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }
                settingsMenu(Texts_NovoPen.purgeLimit, detail: (editedPurgeLimit ?? pen.purgeLimit).title) {
                    Picker(Texts_NovoPen.purgeLimit, selection: Binding(
                        get: { editedPurgeLimit ?? pen.purgeLimit },
                        set: { editedPurgeLimit = $0 }
                    )) {
                        ForEach(NovoPenPurgeLimit.allCases, id: \.self) { limit in
                            Text(limit.title).tag(limit)
                        }
                    }
                }
            } header: {
                Text(Texts_NovoPen.penSettings)
            } footer: {
                Text(Texts_NovoPen.purgeLimitExplanation)
            }

            Section {
                Button(Texts_NovoPen.forgetPen, role: .destructive) {
                    confirmForget = true
                }
            }
        }
        .navigationTitle(pen.model?.title ?? Texts_NovoPen.scanResultTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if hasUnsavedChanges {
                    Button(Texts_Common.save) {
                        guard canSave else { return }
                        devices.save(draft, for: serial)
                        selectedKind = nil
                        editedInsulinName = nil
                        editedImportMode = nil
                        editedPurgeLimit = nil
                    }
                    .disabled(!canSave)
                    .tint(ConstantsAppColors.toolbarAction)
                }

                Button {
                    Task { await scan.scan(serial: serial) }
                } label: {
                    if scan.isScanning {
                        ProgressView()
                    } else {
                        Image(systemName: "wave.3.forward.circle")
                    }
                }
                .accessibilityLabel(Texts_NovoPen.scanPen)
                .tint(ConstantsAppColors.toolbarAction)
                .disabled(hasUnsavedChanges || scan.isScanning)
            }
        }
        .disabled(scan.isScanning)
        .navigationBarBackButtonHidden(scan.isScanning)
        .sheet(item: $scan.review) { review in
            NovoPenImportScanView(review: review) { scan.confirmReview(importing: $0) }
        }
        .modifier(NovoPenResultAlert(scan: scan))
        .alert(Texts_NovoPen.forgetPen, isPresented: $confirmForget) {
            Button(Texts_NovoPen.forgetPenAction, role: .destructive) {
                close()
                devices.save(nil, for: serial)
            }
            Button(Texts_Common.Cancel, role: .cancel) {}
        } message: {
            Text(Texts_NovoPen.forgetPenMessage)
        }
    }

    private func settingsMenu<Options: View>(_ title: String, detail: String, @ViewBuilder options: () -> Options) -> some View {
        Menu(content: options) {
            LabeledContent {
                HStack(spacing: 6) {
                    Text(detail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(ConstantsAppColors.rowDetailText)
            } label: {
                Text(title)
                    .foregroundStyle(ConstantsAppColors.rowTitleText)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(detail)
    }
}

private struct NovoPenColourSection: View {
    let model: NovoPenModel
    @Binding var selection: NovoPenBodyColour?

    var body: some View {
        Section(Texts_NovoPen.penColour) {
            ForEach(model.bodyColours, id: \.self) { colour in
                NovoPenOptionRow(isSelected: selection == colour, action: { selection = colour }) {
                    PenColourSwatch(colour: colour, diameter: 22)
                    Text(colour.title)
                        .foregroundStyle(ConstantsAppColors.rowTitleText)
                }
                .accessibilityLabel(colour.title)
            }
        }
    }
}

private struct NovoPenInsulinRow: View {
    @Binding var name: String

    var body: some View {
        LabeledContent(Texts_NovoPen.insulinName) {
            TextField(Texts_NovoPen.insulinNamePlaceholder, text: $name)
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.plain)
                .foregroundStyle(ConstantsAppColors.rowDetailText)
        }
    }
}

private struct NovoPenKindPickerRow: View {
    @Binding var selection: NovoPenPenKind?

    var body: some View {
        Menu {
            Picker(Texts_NovoPen.treatmentType, selection: $selection) {
                if selection == nil {
                    Text(Texts_NovoPen.selectPenType)
                        .tag(nil as NovoPenPenKind?)
                        .disabled(true)
                }
                ForEach(NovoPenPenKind.allCases, id: \.self) { kind in
                    let treatment = kind.treatmentType
                    Label {
                        Text(kind.title)
                    } icon: {
                        // The treatment glyphs share a shape. Keep their colours in the menu.
                        if let image = UIImage(systemName: treatment.iconSystemName) {
                            Image(uiImage: image.withTintColor(UIColor(treatment.iconColor), renderingMode: .alwaysOriginal))
                                .renderingMode(.original)
                        }
                    }
                    .tag(Optional(kind))
                }
            }
        } label: {
            LabeledContent {
                HStack(spacing: 6) {
                    if let selection {
                        selection.treatmentType.iconView()
                            .accessibilityHidden(true)
                    }
                    Text(selection?.title ?? Texts_NovoPen.selectPenType)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(ConstantsAppColors.rowDetailText)
            } label: {
                Text(Texts_NovoPen.treatmentType)
                    .foregroundStyle(ConstantsAppColors.rowTitleText)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Texts_NovoPen.treatmentType)
        .accessibilityValue(selection?.title ?? Texts_NovoPen.selectPenType)
    }
}

private struct NovoPenOptionRow<Title: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let title: () -> Title

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                title()
                Spacer(minLength: 4)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
