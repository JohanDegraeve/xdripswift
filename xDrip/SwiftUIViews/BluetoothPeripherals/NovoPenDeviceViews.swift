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
            } catch is CancellationError {
                // CoreNFC has already dismissed its sheet. Keep the selection for a retry.
            } catch {
                message = Texts_NovoPen.scanFailed
            }
        }
    }
}

struct NovoPenDetailView: View {
    let serial: String
    let close: () -> Void
    let coreDataManager: CoreDataManager

    @ObservedObject private var devices: NovoPenDevicesModel
    @StateObject private var scan: NovoPenScanModel
    @State private var selectedKind: NovoPenPenKind?
    @State private var editedInsulinName: String?
    @State private var confirmForget = false

    private let initialPen: NovoPenRegistration
    private var pen: NovoPenRegistration { devices.pens[serial] ?? initialPen }
    private var draft: NovoPenRegistration {
        NovoPenRegistration(kind: selectedKind ?? pen.kind, model: pen.model, colour: pen.colour,
                            insulinName: editedInsulinName ?? pen.insulinName)
    }
    private var hasUnsavedChanges: Bool { draft != pen }
    private var canSave: Bool { hasUnsavedChanges && draft.insulinName != nil && !scan.isScanning }

    init(serial: String, pen: NovoPenRegistration,
         devices: NovoPenDevicesModel, coreDataManager: CoreDataManager, close: @escaping () -> Void) {
        self.serial = serial
        self.initialPen = pen
        self.devices = devices
        self.coreDataManager = coreDataManager
        self.close = close
        _scan = StateObject(wrappedValue: NovoPenScanModel(importer: NovoPenDoseImporter(coreDataManager: coreDataManager),
                                                          read: { try await NovoPenScanModel.nfcRead(isKnown: $0) }))
    }

    var body: some View {
        List {
            Section(Texts_NovoPen.penActivity) {
                NavigationLink {
                    NovoPenImportedDosesView(serial: serial, coreDataManager: coreDataManager)
                        .environment(\.managedObjectContext, coreDataManager.mainManagedObjectContext)
                } label: {
                    historyLabel(Texts_NovoPen.importedDoseHistory, systemImage: "list.bullet.clipboard")
                }
                NavigationLink {
                    NovoPenRecentScansView(serial: serial)
                } label: {
                    historyLabel(Texts_NovoPen.recentScans, systemImage: "clock.arrow.circlepath")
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

            Section(Texts_NovoPen.penSettings) {
                NovoPenKindPickerRow(selection: Binding(
                    get: { selectedKind ?? pen.kind },
                    set: { selectedKind = $0 }
                ))
                NovoPenInsulinRow(name: Binding(
                    get: { editedInsulinName ?? pen.insulinName ?? "" },
                    set: { editedInsulinName = $0 }
                ))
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
        .alert(scan.resultTitle, isPresented: $scan.isShowingResult) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            if let message = scan.resultMessage { Text(message) }
        }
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

    private func historyLabel(_ title: String, systemImage: String) -> some View {
        Label {
            Text(title)
                .foregroundStyle(ConstantsAppColors.rowTitleText)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(ConstantsAppColors.rowDetailText)
        }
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
