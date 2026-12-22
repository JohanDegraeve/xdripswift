//
//  CareSensViews.swift
//  xdrip
//

import AVFoundation
import SwiftUI
import VisionKit

struct CareSensAddView: View {
    @ObservedObject var meter: CareSensDual
    let onPair: () -> Void
    @State private var showsLabelScanner = false
    @State private var scannedSerial: String?

    private var nearbyMeters: [CareSensDual.NearbyMeter] {
        let meters = meter.nearbyMeters
        guard let scannedSerial else { return meters }
        let matches = meters.filter { CareSensMeterLabel.matches($0.name, serial: scannedSerial) }
        return matches + meters.filter { !CareSensMeterLabel.matches($0.name, serial: scannedSerial) }
    }

    var body: some View {
        let isScanning = meter.status == .scanning

        List {
            Section {
                Button(action: meter.scanForMeters) {
                    HStack {
                        Text(meter.isBusy ? Texts_CareSens.pairing : Texts_CareSens.scan)
                        Spacer()
                        if isScanning || meter.isBusy {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .disabled(meter.isBusy)
                .accessibilityValue(isScanning ? Texts_BluetoothPeripheralView.scanning : "")
            } footer: {
                Text(meter.isBusy ? Texts_CareSens.pairingCode : Texts_CareSens.pairInstructions)
            }

            if !meter.nearbyMeters.isEmpty && !meter.isBusy {
                Section {
                    ForEach(nearbyMeters) { nearbyMeter in
                        Button {
                            meter.pair(nearbyMeter)
                        } label: {
                            let isMatch = scannedSerial.map { CareSensMeterLabel.matches(nearbyMeter.name, serial: $0) } ?? false
                            NearbyBluetoothDeviceRow(
                                name: nearbyMeter.name,
                                rssi: nearbyMeter.rssi,
                                matchDescription: isMatch ? Texts_CareSens.labelMatch : nil
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if nearbyMeters.count > 1, DataScannerViewController.isSupported {
                        Button(Texts_CareSens.scanLabel) { showsLabelScanner = true }
                    }
                } header: {
                    Text(Texts_CareSens.glucoseMeters)
                        .textCase(nil)
                } footer: {
                    Text(Texts_CareSens.pairingCode)
                }
            }

            if case let .failed(message) = meter.status {
                Section {
                    Text(message)
                        .foregroundStyle(Color(.colorSecondary))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(CareSensDual.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: meter.isRegistered) { if $0 { onPair() } }
        .onDisappear(perform: meter.stopPairing)
        .sheet(isPresented: $showsLabelScanner) {
            NavigationStack {
                CareSensLabelScanner { serial in
                    scannedSerial = serial
                    showsLabelScanner = false
                }
                .navigationTitle(Texts_CareSens.scanLabel)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(Texts_Common.Cancel) { showsLabelScanner = false }
                    }
                }
            }
        }
    }
}

struct CareSensDetailView: View {
    @ObservedObject var meter: CareSensDual
    let onRemove: () -> Void
    @State private var showsReview = false
    @State private var confirmsRemoval = false

    var body: some View {
        List {
            Section {
                LabeledContent(Texts_CareSens.status) {
                    HStack(spacing: 6) {
                        if meter.status == .synced {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(ConstantsAppColors.normal)
                                .accessibilityHidden(true)
                        }
                        Text(meter.status.title)
                    }
                }
                LabeledContent(Texts_CareSens.lastSync, value: meter.lastSync?.formatted(date: .abbreviated, time: .shortened) ?? Texts_CareSens.neverSynced)

                if meter.status == .synced, let summary = meter.lastImport {
                    if summary.importedCount > 0 || summary.deferred == 0 {
                        LabeledContent(Texts_CareSens.lastImport, value: summary.importedCount == 0 ? Texts_CareSens.noNewReadings
                                       : String.localizedStringWithFormat(Texts_CareSens.importedCounts, summary.glucose, summary.ketones))
                    }
                    if summary.deferred > 0 {
                        LabeledContent(Texts_CareSens.deferredReadings, value: summary.deferred.formatted())
                    }
                }
            } footer: {
                Text(meter.review == nil ? Texts_CareSens.automaticSyncInstructions : Texts_CareSens.reviewInstructions)
                if meter.clockNeedsChecking { Text(Texts_CareSens.clockMismatch) }
            }

            Section {
                if meter.review != nil {
                    Button(Texts_CareSens.reviewHistory) { showsReview = true }
                } else {
                    Button(Texts_CareSens.syncNow, action: meter.syncNow)
                        .disabled(meter.isBusy)
                }
            } footer: {
                if meter.review == nil { Text(Texts_CareSens.manualSyncInstructions) }
            }

            Section {
                Button(Texts_CareSens.removeMeter, role: .destructive) { confirmsRemoval = true }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(CareSensDual.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { showsReview = meter.review != nil }
        .onChange(of: meter.review?.id) { showsReview = $0 != nil }
        .onChange(of: meter.isRegistered) { if !$0 { onRemove() } }
        .sheet(isPresented: $showsReview) {
            if let review = meter.review {
                CareSensReviewView(meter: meter, review: review)
            }
        }
        .confirmationDialog(Texts_CareSens.removeMeter, isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button(Texts_CareSens.removeMeter, role: .destructive, action: meter.removeMeter)
        } message: {
            Text(Texts_CareSens.removeMeterMessage)
        }
    }

}

extension CareSensDual.Status {
    var title: String {
        switch self {
        case .scanning, .connecting, .waiting:
            return Texts_CareSens.waitingForMeter
        case .syncing:
            return Texts_CareSens.syncing
        case .reviewRequired:
            return Texts_CareSens.reviewRequired
        case .synced:
            return Texts_CareSens.synced
        case let .failed(message):
            return message
        case .idle:
            return Texts_CareSens.ready
        }
    }
}

private struct CareSensReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var meter: CareSensDual
    let review: CareSensDual.Review
    @State private var selection: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                if case let .failed(message) = meter.status {
                    Text(message)
                        .foregroundStyle(ConstantsAppColors.urgent)
                }

                let calendar = Calendar.current
                let days = Dictionary(grouping: review.readings) { calendar.startOfDay(for: $0.date) }
                let timestampSamples = TreatmentImportRow.timestampSamples(for: review.readings.first?.date ?? .now)
                ForEach(days.keys.sorted(by: >), id: \.self) { day in
                    Section {
                        ForEach(days[day] ?? []) { reading in
                            readingRow(reading, timestampSamples: timestampSamples)
                        }
                    } header: {
                        Text(day.formatted(.dateTime.weekday(.wide).year().month(.twoDigits).day(.twoDigits)))
                            .textCase(nil)
                    }
                }

                Section {
                    if review.readings.isEmpty {
                        Text(Texts_CareSens.noHistory)
                            .foregroundStyle(Color(.colorSecondary))
                    } else {
                        Button(Texts_CareSens.selectAll) { selection = Set(review.readings.map(\.id)) }
                            .disabled(selection.count == review.readings.count)
                    }
                    Button(Texts_CareSens.skipHistory) { meter.saveReview(selection: []) }
                } footer: {
                    Text(Texts_CareSens.reviewInstructions)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(Texts_CareSens.reviewHistory)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Texts_Common.Cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(Texts_NovoPen.importAction) { meter.saveReview(selection: selection) }
                        .tint(ConstantsAppColors.toolbarAction)
                        .disabled(selection.isEmpty)
                }
            }
        }
    }

    private func readingRow(_ reading: CareSensReading, timestampSamples: [String]) -> some View {
        let isSelected = selection.contains(reading.id)
        return TreatmentImportRow(
            date: reading.date,
            timestampSamples: timestampSamples,
            treatmentType: reading.type,
            value: reading.type.measurementValueText(reading.value, qualifier: reading.qualifier),
            unit: reading.type.measurementUnitText(reading.value, qualifier: reading.qualifier),
            isSelected: isSelected,
            selectionLabel: reading.type.asString(),
            selectionValue: isSelected ? Texts_Common.yes : Texts_Common.no
        ) {
            if isSelected {
                selection.remove(reading.id)
            } else {
                selection.insert(reading.id)
            }
        }
    }
}

private struct CareSensLabelScanner: View {
    let onScan: (String) -> Void
    @State private var cameraAvailable: Bool?

    var body: some View {
        Group {
            if cameraAvailable == true {
                CareSensLabelCamera(onScan: onScan) { cameraAvailable = false }
                    .overlay(alignment: .bottom) {
                        Text(Texts_CareSens.labelInstructions)
                            .padding()
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding()
                    }
            } else if cameraAvailable == false {
                Text(Texts_CareSens.labelCameraUnavailable)
                    .foregroundStyle(Color(.colorSecondary))
                    .padding()
            } else {
                ProgressView()
            }
        }
        .task {
            guard cameraAvailable == nil else { return }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                cameraAvailable = DataScannerViewController.isAvailable
            case .notDetermined:
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                cameraAvailable = granted && DataScannerViewController.isAvailable
            default:
                cameraAvailable = false
            }
        }
    }
}

private struct CareSensLabelCamera: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.dataMatrix])],
                                                qualityLevel: .accurate, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        DispatchQueue.main.async {
            do {
                try scanner.startScanning()
            } catch {
                onFailure()
            }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: (String) -> Void
        private var hasScanned = false

        init(onScan: @escaping (String) -> Void) {
            self.onScan = onScan
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !hasScanned else { return }
            for item in addedItems {
                guard case let .barcode(barcode) = item, let payload = barcode.payloadStringValue,
                      let serial = CareSensMeterLabel.serialNumber(from: payload) else { continue }
                hasScanned = true
                scanner.stopScanning()
                onScan(serial)
                return
            }
        }
    }
}
