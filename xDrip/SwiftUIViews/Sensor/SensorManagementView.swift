//
//  SensorManagementView.swift
//  xdrip
//
//  Created by Paul Plant on 15/6/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI
import Combine

/// Sensor summary and the start, stop and calibration workflows opened from Home.
///
/// Sensor and calibration changes are passed back to the application coordinator. The view only
/// owns temporary form and confirmation state.
struct SensorManagementView: View {
    @Environment(\.presentationMode) var presentationMode: Binding<PresentationMode>

    let activeSensorProvider: () -> Sensor?
    let transmitterProvider: () -> CGMTransmitter?
    let dexcomG7Provider: () -> DexcomG7?
    let calibrationsAccessor: CalibrationsAccessor
    let bgReadingsAccessor: BgReadingsAccessor
    let sensorNoiseManager: SensorNoiseManager
    let onStartSensor: (SensorStartRequest) -> Void
    let onStopSensor: () -> Void
    let onSubmitCalibration: (CalibrationSubmission) -> String?
    let initiallyShowsCalibration: Bool

    @State private var refreshView = false
    @State private var showingStartDateSheet = false
    @State private var showingStartCodeSheet = false
    @State private var showingStopConfirmation = false
    @State private var showingCalibrationSheet = false
    @State private var showingSensorDetails = false
    @State private var showingNoSensorCodeConfirmation = false
    @State private var showingCalibrationStatusDetails = false
    @State private var showingExpiredTransmitterAlert = false
    @State private var expiredTransmitterIsAnubis = false
    @State private var sensorNoiseSensitivity = UserDefaults.standard.sensorNoiseSensitivity
    @State private var persistentNoise: Double?
    @State private var persistentNoiseSensorID: String?
    @State private var pendingStartSensorCode: String?
    @State private var pendingStartSensorLabel: DexcomG6SensorLabel?

    private let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    private let nilString = "-"

    var body: some View {
        let state = currentState()

        if initiallyShowsCalibration, state.canEnterCalibration {
            CalibrationView(
                canCalibrate: state.canCalibrate,
                shouldWarnOnLargeCalibrationStep: state.shouldWarnOnLargeCalibrationStep,
                currentBgDisplay: state.currentBgDisplay,
                readiness: state.calibrationReadiness,
                isMgDl: isMgDl,
                allowableBgRange: state.allowableCalibrationBgRange,
                onSubmitCalibration: onSubmitCalibration,
                onCalibrationSaved: {}
            )
        } else {
            sensorManagementView(state: state)
        }
    }

    private func sensorManagementView(state: SensorManagementState) -> some View {
        NavigationView {
            VStack(spacing: 0) {
                if state.hasTransmitter {
                    HStack(spacing: 12) {
                        if state.canStartSensor || state.canStopSensor {
                            Button(role: state.canStopSensor ? .destructive : nil, action: {
                                if state.canStopSensor {
                                    showingStopConfirmation = true
                                } else {
                                    handleStartTap()
                                }
                            }) {
                                Text(state.canStopSensor ? Texts_HomeView.stopSensorActionTitle : Texts_HomeView.startSensorActionTitle)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(state.canStopSensor ? .red : .green)
                        }

                        Button(action: {
                            showingCalibrationSheet = true
                        }) {
                            Text(
                                state.transmitterCalibrationStatus?.isInProgress == true
                                    ? Texts_HomeView.sensorManagementCalibrationInProgress
                                    : Texts_HomeView.calibrationButton
                            )
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(.systemBlue))
                        .disabled(!state.canEnterCalibration)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }

                List {
                    if state.hasTransmitter {
                        Section(header: Text(Texts_HomeView.sensorManagementSummaryTitle), footer: summaryFooter(for: state)) {
                            statusRow(state: state)
                                .id(refreshView)

                            if state.sensorInformationRows.isEmpty {
                                row(
                                    title: Texts_HomeView.sensorManagementCGMType,
                                    data: state.bannerTitle,
                                    dexcomConnectionMode: state.dexcomConnectionMode
                                )
                            } else {
                                NavigationLink {
                                    SensorInformationView(rows: state.sensorInformationRows)
                                } label: {
                                    row(
                                        title: Texts_HomeView.sensorManagementCGMType,
                                        data: state.bannerTitle,
                                        dexcomConnectionMode: state.dexcomConnectionMode
                                    )
                                }
                            }

                            Button {
                                showingSensorDetails = true
                            } label: {
                                HStack {
                                    Text(Texts_HomeView.sensorManagementElapsed)
                                        .foregroundStyle(Color(.colorPrimary))
                                    Spacer()
                                    Text(state.sessionLifetimeString)
                                        .foregroundStyle(Color(.colorSecondary))
                                        .multilineTextAlignment(.trailing)
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(Color(.tertiaryLabel))
                                }
                            }
                        }

                        if state.showsNoise {
                            Section(header: Text(Texts_HomeView.sensorManagementNoiseTitle)) {
                                if let sensorID = state.sensorID, let sensorStartDate = state.sensorStartDate {
                                    NavigationLink {
                                        SensorNoiseHistoryView(
                                            sensorID: sensorID,
                                            sensorStartDate: sensorStartDate,
                                            sensorNoiseManager: sensorNoiseManager,
                                            isMgDl: isMgDl,
                                            currentMeasurementsDetail: state.noiseMeasurementsDetail
                                        )
                                    } label: {
                                        SensorNoiseSummaryRow(
                                            shortTermNoise: state.shortTermNoise,
                                            longTermNoise: state.longTermNoise,
                                            persistentNoise: state.persistentNoise,
                                            state: state.noiseState,
                                            isMgDl: isMgDl
                                        )
                                    }
                                }

                                sensorNoiseSensitivityRow()
                            }
                        }

                        Section(header: Text(Texts_HomeView.sensorManagementHistoryTitle), footer: calibrationFooter(for: state)) {
                            NavigationLink {
                                CalibrationHistoryView(
                                    currentCalibration: state.currentCalibration,
                                    calibrationHistory: state.calibrationHistory,
                                    isMgDl: isMgDl
                                )
                            } label: {
                                row(title: Texts_HomeView.sensorManagementLastCalibration, data: state.calibrationSummary)
                            }
                            .disabled(!state.hasCalibrationHistory)

                            if let transmitterCalibrationStatus = state.transmitterCalibrationStatus {
                                Button {
                                    showingCalibrationStatusDetails = true
                                } label: {
                                    HStack {
                                        Text(Texts_HomeView.statusActionTitle)
                                            .foregroundStyle(ConstantsAppColors.rowTitleText)
                                        Spacer()
                                        HStack(spacing: 8) {
                                            Circle()
                                                .fill(transmitterCalibrationStatus.indicatorColor.color)
                                                .frame(width: 10, height: 10)
                                            Text(transmitterCalibrationStatus.shortDescription)
                                                .multilineTextAlignment(.trailing)
                                                .foregroundStyle(ConstantsAppColors.rowDetailText)
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(Color(.tertiaryLabel))
                                    }
                                }
                            }
                        }
                    } else {
                        Section {
                            VStack(spacing: 10) {
                                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(Color(.colorSecondary))

                                Text(Texts_HomeView.sensorManagementNoTransmitterNote)
                                    .font(.headline)
                                    .multilineTextAlignment(.center)
                                    .foregroundStyle(Color(.colorPrimary))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                        }
                    }
                }
            }
            .ipadReadableContentWidth(860)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(Texts_HomeView.sensorManagementTitle)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    SheetCloseButton {
                        self.presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    OnlineHelpButton(topic: .sensorManagement)
                }
            }
        }
        .colorScheme(.dark)
        .onAppear {
            refreshSensorNoiseSensitivity()
            refreshPersistentNoise()
        }
        .onReceive(timer) { _ in
            refreshView.toggle()
            refreshPersistentNoiseIfSensorChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sensorNoiseHistoryDidChange)) { notification in
            guard notification.object as? String == activeSensorProvider()?.id else { return }
            refreshPersistentNoise(rebuildIfNeeded: false)
        }
        .alert(Texts_HomeView.sensorManagementSessionDetails, isPresented: $showingSensorDetails) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            Text(state.sensorDetailsMessage)
        }
        .alert(Texts_HomeView.statusActionTitle, isPresented: $showingCalibrationStatusDetails) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            if let transmitterCalibrationStatus = state.transmitterCalibrationStatus {
                Text(calibrationStatusText(transmitterCalibrationStatus))
            }
        }
        .alert(Texts_HomeView.sensorManagementTransmitterExpiredTitle, isPresented: $showingExpiredTransmitterAlert) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            Text(expiredTransmitterMessage)
        }
        .alert(Texts_Common.warning, isPresented: $showingStopConfirmation) {
            Button(Texts_Common.Cancel, role: .cancel) {}
            Button(Texts_Common.yes, role: .destructive) {
                onStopSensor()
                refreshView.toggle()
            }
        } message: {
            Text(Texts_HomeView.stopSensorConfirmation)
        }
        .alert(Texts_HomeView.noSensorCodeSelectedTitle, isPresented: $showingNoSensorCodeConfirmation) {
            Button(Texts_Common.Cancel, role: .cancel) {
                pendingStartSensorCode = nil
                pendingStartSensorLabel = nil
            }
            Button(Texts_HomeView.sensorCodeContinue) {
                startSensorWithPendingCode()
            }
        } message: {
            Text(Texts_HomeView.noSensorCodeSelectedMessage)
        }
        .sheet(isPresented: $showingStartDateSheet) {
            SensorStartDateView(
                onCancel: {
                    showingStartDateSheet = false
                },
                onStart: { startDate in
                    showingStartDateSheet = false
                    onStartSensor(SensorStartRequest(startDate: startDate))
                    refreshView.toggle()
                }
            )
        }
        .sheet(isPresented: $showingStartCodeSheet) {
            NavigationStack {
                SensorStartCodeView(
                    onCancel: {
                        showingStartCodeSheet = false
                    },
                    onSubmit: submitStartSensorCode
                )
            }
        }
        .sheet(isPresented: $showingCalibrationSheet) {
            CalibrationView(
                canCalibrate: state.canCalibrate,
                shouldWarnOnLargeCalibrationStep: state.shouldWarnOnLargeCalibrationStep,
                currentBgDisplay: state.currentBgDisplay,
                readiness: state.calibrationReadiness,
                isMgDl: isMgDl,
                allowableBgRange: state.allowableCalibrationBgRange,
                onSubmitCalibration: onSubmitCalibration,
                onCalibrationSaved: {
                    refreshView.toggle()
                }
            )
        }
    }

    private func sensorNoiseSensitivityRow() -> some View {
        NavigationLink {
            SensorNoiseSensitivitySelectionView(
                selectedSensitivity: sensorNoiseSensitivity,
                onSelect: updateSensorNoiseSensitivity
            )
        } label: {
            HStack {
                Text(Texts_SettingsView.sensorNoiseSensitivity)

                Spacer()

                Text(sensorNoiseSensitivity.description)
                    .foregroundStyle(Color(.colorSecondary))
            }
        }
    }

    /// Keeps the parent Sensor Noise row aligned with the persisted sensitivity.
    private func refreshSensorNoiseSensitivity() {
        sensorNoiseSensitivity = UserDefaults.standard.sensorNoiseSensitivity
    }

    /// Stores the app-wide sensitivity and updates the parent row immediately.
    private func updateSensorNoiseSensitivity(_ sensitivity: SensorNoiseSensitivity) {
        UserDefaults.standard.sensorNoiseSensitivity = sensitivity
        sensorNoiseSensitivity = sensitivity
    }

    /// Keeps the compact 12-hour value aligned with the same persisted history used by Noise History.
    private func refreshPersistentNoise(rebuildIfNeeded: Bool = true) {
        guard let sensor = activeSensorProvider() else {
            persistentNoiseSensorID = nil
            persistentNoise = nil
            return
        }

        persistentNoiseSensorID = sensor.id
        persistentNoise = sensorNoiseManager.historySnapshot(
            sensorID: sensor.id,
            sessionStartDate: sensor.startDate
        )?.persistentNoise

        guard rebuildIfNeeded else { return }

        sensorNoiseManager.rebuildHistoryIfNeeded(sensorID: sensor.id, sessionStartDate: sensor.startDate) {
            guard activeSensorProvider()?.id == sensor.id else { return }
            refreshPersistentNoise(rebuildIfNeeded: false)
        }
    }

    private func refreshPersistentNoiseIfSensorChanged() {
        guard activeSensorProvider()?.id != persistentNoiseSensorID else { return }
        refreshPersistentNoise()
    }

    private func handleStartTap() {
        if let isAnubis = expiredDexcomG6TransmitterIsAnubis() {
            expiredTransmitterIsAnubis = isAnubis
            showingExpiredTransmitterAlert = true
            return
        }

        let state = currentState()

        if state.needsSensorStartTime {
            showingStartDateSheet = true
        } else if state.needsSensorStartCode {
            showingStartCodeSheet = true
        } else {
            onStartSensor(SensorStartRequest(startDate: Date()))
            refreshView.toggle()
        }
    }

    private var expiredTransmitterMessage: String {
        guard expiredTransmitterIsAnubis else {
            return Texts_HomeView.sensorManagementTransmitterExpiredMessage
        }

        return Texts_HomeView.sensorManagementTransmitterExpiredMessage
            + "\n\n"
            + Texts_HomeView.sensorManagementAnubisRestartSuggestion
    }

    /// G5 shares this transmitter class, so its sensor-code requirement identifies the native G6 path.
    /// Returns whether an expired transmitter is Anubis, or nil when the check does not apply.
    private func expiredDexcomG6TransmitterIsAnubis() -> Bool? {
        guard let transmitter = transmitterProvider() as? CGMG5Transmitter,
              transmitter.needsSensorStartCode(),
              let transmitterStartDate = transmitter.transmitterStartDate else { return nil }

        let expiryDays = transmitter.isAnubis
            ? ConstantsMaster.transmitterExpiryDaysDexcomG6Anubis
            : ConstantsMaster.transmitterExpiryDaysDexcomG5G6
        let expiryDate = transmitterStartDate.addingTimeInterval(TimeInterval(days: expiryDays))
        guard Date() >= expiryDate else { return nil }

        return transmitter.isAnubis
    }

    private func submitStartSensorCode(_ codeToSubmit: String, sensorLabel: DexcomG6SensorLabel?) {
        let normalizedCode = codeToSubmit.isEmpty ? "0000" : codeToSubmit

        showingStartCodeSheet = false

        if normalizedCode == "0000" {
            pendingStartSensorCode = normalizedCode
            pendingStartSensorLabel = sensorLabel
            showingNoSensorCodeConfirmation = true
        } else {
            onStartSensor(
                SensorStartRequest(
                    startDate: Date(),
                    requestedSensorCode: normalizedCode,
                    sensorLabel: sensorLabel
                )
            )
            refreshView.toggle()
        }
    }

    private func startSensorWithPendingCode() {
        onStartSensor(
            SensorStartRequest(
                startDate: Date(),
                requestedSensorCode: pendingStartSensorCode ?? "0000",
                sensorLabel: pendingStartSensorLabel
            )
        )
        pendingStartSensorCode = nil
        pendingStartSensorLabel = nil
        refreshView.toggle()
    }

    private func actionFooter(for state: SensorManagementState) -> some View {
        Group {
            if let actionNote = state.sensorActionNote {
                Text(actionNote)
            }
        }
    }

    private func summaryFooter(for state: SensorManagementState) -> some View {
        Group {
            if let expiryFooter = state.expiryFooter {
                Text(expiryFooter)
            }
        }
    }

    private func calibrationFooter(for state: SensorManagementState) -> some View {
        Group {
            if let calibrationNote = state.calibrationNote {
                Text(calibrationNote)
            }
        }
    }

    private func statusRow(state: SensorManagementState) -> some View {
        HStack {
            Text(Texts_HomeView.statusActionTitle)
            Spacer()
            HStack(spacing: 8) {
                Circle()
                    .fill(state.statusColor)
                    .frame(width: 10, height: 10)
                Text(state.statusTitle)
                    .foregroundStyle(state.usesNormalStatusTextColor ? Color(.colorSecondary) : state.statusColor)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private func row(
        title: String,
        data: String,
        dataColor: Color = ConstantsAppColors.rowDetailText,
        dexcomConnectionMode: DexcomConnectionMode? = nil
    ) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(ConstantsAppColors.rowTitleText)
            Spacer()
            HStack(spacing: 4) {
                if let mode = dexcomConnectionMode {
                    Image(systemName: mode.systemImage)
                        .foregroundStyle(mode.color)
                        .accessibilityLabel(dexcomModeAccessibilityLabel(mode))
                }

                Text(data)
                    .multilineTextAlignment(.trailing)
            }
            .foregroundStyle(dataColor)
        }
    }

    private func dexcomModeAccessibilityLabel(_ mode: DexcomConnectionMode) -> String {
        mode == .coexistence
            ? Texts_BluetoothPeripheralView.runningInCoexistenceMode
            : Texts_BluetoothPeripheralView.runningInPrimaryMode
    }

    /// Converts the transmitter's existing sensor-status severity into the SwiftUI color used by
    /// Sensor Management. Keeping the original severity means a pre-glucose failure remains
    /// visible while the expected stopped state can still use the separate neutral presentation.
    private func dexcomSensorStatusColor(_ indicatorColor: DexcomSensorStatusIndicatorColor) -> Color {
        switch indicatorColor {
        case .green:
            return .green
        case .yellow:
            return Color(.systemYellow)
        case .orange:
            return Color(.systemOrange)
        case .red:
            return .red
        }
    }

    private func displayEditableBgValue(_ valueInMgDl: Double) -> String {
        valueInMgDl.mgDlToMmolAndToString(mgDl: isMgDl)
    }

    private func sensorDetailsMessage(
        sensorDescription: String,
        startDate: Date?,
        expiryDate: Date?,
        elapsedString: String,
        remainingString: String,
        warmupReadyTimeString: String?,
        sensorInformationRows: [SensorManagementInformationRow]
    ) -> String {
        var detailLines = [
            Texts_HomeView.sensor + ": " + sensorDescription,
            Texts_HomeView.sensorManagementStarted + ": " + (startDate?.toStringInUserLocale(timeStyle: .short, dateStyle: .medium) ?? nilString),
            Texts_HomeView.sensorManagementEnds + ": " + (expiryDate?.toStringInUserLocale(timeStyle: .short, dateStyle: .medium) ?? nilString),
            Texts_HomeView.sensorManagementElapsed + ": " + elapsedString,
            Texts_HomeView.sensorManagementRemaining + ": " + remainingString
        ]

        if let warmupReadyTimeString {
            detailLines.append(Texts_BluetoothPeripheralView.warmingUpUntil + ": " + warmupReadyTimeString)
        }

        if !sensorInformationRows.isEmpty {
            detailLines.append("")
            detailLines.append(contentsOf: sensorInformationRows.map { $0.title + ": " + $0.value })
        }

        return detailLines.joined(separator: "\n")
    }

    private func currentState() -> SensorManagementState {
        let transmitter = transmitterProvider()
        let activeSensor = activeSensorProvider()
        let transmitterType = transmitter?.cgmTransmitterType()
        let dexcomG7 = transmitterType == .dexcomG7 ? dexcomG7Provider() : nil
        let sensorDescription: String
        if let libre3 = transmitter as? CGMLibre3Transmitter {
            sensorDescription = libre3.productName
        } else if activeSensor != nil {
            sensorDescription = UserDefaults.standard.activeSensorDescription ?? Texts_HomeView.sensor
        } else if let dexcomG7 {
            // A G7-family sensor manages its own session. Before the first usable glucose creates
            // the internal xDrip4iOS sensor, the Bluetooth device still contains enough
            // information to identify whether it is G7, ONE+, or Stelo. Showing that real product
            // name avoids implying that no CGM has been configured during automatic warm-up.
            sensorDescription = DexcomProductNameResolver.title(
                transmitterType: .dexcomG7,
                transmitterID: dexcomG7.blePeripheral.transmitterId,
                bluetoothName: dexcomG7.blePeripheral.name
            ) ?? CGMTransmitterType.dexcomG7.rawValue
        } else {
            sensorDescription = Texts_HomeView.sensorManagementNoSensor
        }
        let startDate = activeSensor?.startDate
        let maxSensorAgeInDays = transmitter?.maxSensorAgeInDays() ?? 0

        let sensorType = transmitterType?.sensorType()
        let dexcomConnectionMode: DexcomConnectionMode?
        if activeSensor == nil {
            dexcomConnectionMode = nil
        } else if let transmitter = transmitter as? CGMG5Transmitter {
            dexcomConnectionMode = DexcomConnectionMode(useOtherApp: transmitter.useOtherApp)
        } else if let transmitter = transmitter as? CGMG7Transmitter {
            dexcomConnectionMode = DexcomConnectionMode(useOtherApp: transmitter.useOtherApp)
        } else {
            dexcomConnectionMode = nil
        }
        let isAnubis = transmitter?.isAnubisG6() ?? false
        let warmupMinutes: Double?

        switch sensorType {
        case .Libre:
            warmupMinutes = transmitter?.sensorWarmupDurationInMinutes() ?? ConstantsMaster.minimumSensorWarmUpRequiredInMinutes
        case .Dexcom:
            if transmitterType == .dexcomG7 {
                warmupMinutes = ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG7
            } else {
                warmupMinutes = isAnubis ? ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG6Anubis : ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG5G6
            }
        case .Medtrum:
            warmupMinutes = nil
        case .none:
            warmupMinutes = nil
        }

        let elapsedMinutes = startDate.map { Double(Calendar.current.dateComponents([.minute], from: $0, to: Date()).minute ?? 0) }
        let remainingMinutes = (elapsedMinutes != nil && maxSensorAgeInDays > 0) ? ((maxSensorAgeInDays * 24 * 60) - (elapsedMinutes ?? 0)) : nil
        let expiryDate = SensorExpirySnapshot.expiryDate(startDate: startDate, lifetimeDays: maxSensorAgeInDays)

        let warmupReadyTimeString: String?
        if let startDate = startDate, let warmupMinutes = warmupMinutes, let elapsedMinutes = elapsedMinutes, elapsedMinutes < warmupMinutes {
            let readyDate = startDate.addingTimeInterval(TimeInterval(minutes: warmupMinutes))
            warmupReadyTimeString = readyDate.toStringInUserLocale(timeStyle: .short, dateStyle: .none)
        } else {
            warmupReadyTimeString = nil
        }

        let statusTitle: String
        let statusColor: Color
        let dexcomG7AlgorithmState = dexcomG7?.sensorStatus.flatMap { status in
            DexcomAlgorithmState.allCases.first { $0.description == status }
        }

        if activeSensor == nil, dexcomG7 != nil {
            // A newly inserted G7 can briefly report `SessionStopped` before it begins its own
            // session. Once the transmitter reports `SensorWarmup`, use that real state even
            // though no glucose has arrived yet. Other algorithm states remain visible so a
            // genuine expiry or sensor failure is never hidden behind the neutral waiting text.
            switch dexcomG7AlgorithmState {
            case .some(.SensorWarmup):
                statusTitle = Texts_HomeView.sensorManagementStatusWarmingUp
                statusColor = Color(.systemYellow)
            case .none, .some(.None), .some(.SessionStopped):
                statusTitle = Texts_HomeView.sensorManagementWaitingForSensorStart
                statusColor = Color(.systemGray)
            case let .some(algorithmState):
                statusTitle = algorithmState.description
                statusColor = dexcomSensorStatusColor(algorithmState.indicatorColor)
            }
        } else if activeSensor == nil {
            statusTitle = Texts_HomeView.sensorManagementStatusNotStarted
            statusColor = Color(.systemGray)
        } else if warmupReadyTimeString != nil {
            statusTitle = Texts_HomeView.sensorManagementStatusWarmingUp
            statusColor = Color.orange
        } else if let remainingMinutes = remainingMinutes, remainingMinutes < 0 {
            statusTitle = Texts_HomeView.sensorManagementStatusExpired
            statusColor = Color.red
        } else {
            statusTitle = Texts_HomeView.sensorManagementStatusActive
            statusColor = Color.green
        }
        let usesNormalStatusTextColor = activeSensor != nil && warmupReadyTimeString == nil && !(remainingMinutes.map { $0 < 0 } ?? false)

        let expiryFooter: String?
        if activeSensor != nil, warmupReadyTimeString == nil, maxSensorAgeInDays > 0, let expiryDate {
            expiryFooter = String(
                format: Texts_HomeView.sensorManagementExpiryFooterFormat,
                expiryDate.toStringInUserLocale(timeStyle: .short, dateStyle: .medium)
            )
        } else {
            expiryFooter = nil
        }

        let secondarySessionTitle: String
        let secondarySessionValue: String
        let secondarySessionColor: Color
        let showsRemainingRow: Bool

        if let warmupReadyTimeString {
            secondarySessionTitle = Texts_BluetoothPeripheralView.warmingUpUntil
            secondarySessionValue = warmupReadyTimeString
            secondarySessionColor = Color(.colorSecondary)
            showsRemainingRow = false
        } else {
            secondarySessionTitle = Texts_HomeView.sensorManagementElapsed
            secondarySessionValue = startDate?.daysAndHoursAgo() ?? nilString
            secondarySessionColor = Color(.colorSecondary)
            showsRemainingRow = true
        }

        let remainingColor: Color
        if let remainingMinutes {
            if remainingMinutes < 0 {
                remainingColor = ConstantsHomeView.sensorProgressExpiredSwiftUI
            } else if remainingMinutes <= ConstantsHomeView.sensorProgressViewUrgentInMinutes {
                remainingColor = ConstantsHomeView.sensorProgressViewProgressColorUrgentSwiftUI
            } else if remainingMinutes <= ConstantsHomeView.sensorProgressViewWarningInMinutes {
                remainingColor = ConstantsHomeView.sensorProgressViewProgressColorWarningSwiftUI
            } else {
                remainingColor = Color(.colorSecondary)
            }
        } else {
            remainingColor = Color(.colorSecondary)
        }

        let elapsedString = startDate?.daysAndHoursAgo() ?? nilString
        let displayRemainingString = remainingMinutes.map { $0 < 0 ? "-" + abs($0).minutesToDaysAndHours() : $0.minutesToDaysAndHours() } ?? nilString
        let sessionLifetimeString = elapsedString
        let sessionLifetimeColor = Color(.colorSecondary)

        let sensorInformationRows = sensorInformationRows(
            activeSensor: activeSensor,
            isDexcomG6: transmitter?.needsSensorStartCode() == true,
            dexcomG7SensorLabel: dexcomG7?.storedSensorLabel
        )

        let sensorDetailsMessage = sensorDetailsMessage(
            sensorDescription: sensorDescription,
            startDate: startDate,
            expiryDate: expiryDate,
            elapsedString: elapsedString,
            remainingString: displayRemainingString,
            warmupReadyTimeString: warmupReadyTimeString,
            sensorInformationRows: sensorInformationRows
        )

        let noiseMeasurementsDetail: String?
        if let startDate {
            noiseMeasurementsDetail = sensorDescription + " (" + startDate.daysAndHoursAgo() + ")"
        } else {
            noiseMeasurementsDetail = nil
        }

        let canManageSensor = UserDefaults.standard.isMaster && (transmitter?.cgmTransmitterType().allowManualSensorStart() ?? false)
        let sensorActionNote: String?
        if !UserDefaults.standard.isMaster {
            sensorActionNote = Texts_HomeView.sensorManagementNotAvailableInFollower
        } else if transmitter == nil {
            sensorActionNote = Texts_HomeView.sensorManagementNoTransmitterNote
        } else if !(transmitter?.cgmTransmitterType().allowManualSensorStart() ?? false) {
            sensorActionNote = Texts_HomeView.sensorManagementAutomaticSessionNote
        } else {
            sensorActionNote = nil
        }

        let currentCalibration = calibrationsAccessor
            .lastCalibrationForActiveSensor(withActivesensor: activeSensor)
            .map(SensorManagementCalibrationDisplay.init)
        let calibrationHistory = activeSensor.map { activeSensor in
            calibrationsAccessor
                .getLatestCalibrations(howManyDays: 4, forSensor: activeSensor)
                .map(SensorManagementCalibrationDisplay.init)
                // The latest valid calibration is already shown in its own section.
                .filter { $0.id != currentCalibration?.id }
        } ?? []

        let firstCalibration = activeSensor.flatMap { calibrationsAccessor.firstCalibrationForActiveSensor(withActivesensor: $0) }
        let transmitterCalibrationStatus = transmitter?.transmitterCalibrationStatus()
        let calibrationNote: String?
        let canCalibrate: Bool
        let showCalibrationUnavailableRow: Bool

        if !UserDefaults.standard.isMaster {
            canCalibrate = false
            showCalibrationUnavailableRow = false
            calibrationNote = Texts_HomeView.sensorManagementNotAvailableInFollower
        } else if transmitter == nil {
            canCalibrate = false
            showCalibrationUnavailableRow = false
            calibrationNote = Texts_HomeView.theresNoCGMTransmitterActive
        } else if activeSensor == nil {
            canCalibrate = false
            showCalibrationUnavailableRow = false
            calibrationNote = Texts_HomeView.startSensorBeforeCalibration
        } else if transmitterCalibrationStatus?.preventsCalibrationSubmission == true {
            canCalibrate = false
            showCalibrationUnavailableRow = false
            calibrationNote = transmitterCalibrationStatus == .notPermitted
                ? Texts_HomeView.sensorManagementCalibrationNotPermittedNote
                : nil
        } else if transmitter?.isWebOOPEnabled() == true && transmitter?.overruleIsWebOOPEnabled() == false {
            canCalibrate = false
            showCalibrationUnavailableRow = true
            calibrationNote = nil
        } else if firstCalibration == nil && transmitter?.overruleIsWebOOPEnabled() == false {
            let readingCount = bgReadingsAccessor.getLatestBgReadings(limit: 36, fromDate: nil, forSensor: activeSensor, ignoreRawData: false, ignoreCalculatedValue: true, includingSuppressed: true).count
            canCalibrate = false
            showCalibrationUnavailableRow = false
            calibrationNote = readingCount > 1 ? Texts_Calibrations.calibrationNotificationRequestBody : Texts_HomeView.thereMustBeAreadingBeforeCalibration
        } else {
            canCalibrate = true
            showCalibrationUnavailableRow = false
            calibrationNote = nil
        }

        let lastCalibration = currentCalibration ?? calibrationHistory.first
        let hasCalibrationHistory = lastCalibration != nil || !calibrationHistory.isEmpty
        let calibrationSummary: String
        if let lastCalibration {
            calibrationSummary = lastCalibration.timeStamp.formatted(date: .abbreviated, time: .shortened)
        } else if showCalibrationUnavailableRow {
            calibrationSummary = Texts_Common.notAvailable
        } else {
            calibrationSummary = nilString
        }

        let rawNoiseState = activeSensor.flatMap { SensorNoiseState(rawValue: $0.noiseStateRaw) } ?? .collecting
        let noiseState = ConstantsSensorNoise.displayState(
            rawState: rawNoiseState,
            shortTermNoise: activeSensor?.shortTermNoise?.doubleValue,
            longTermNoise: activeSensor?.longTermNoise?.doubleValue,
            sensitivity: UserDefaults.standard.sensorNoiseSensitivity
        )
        let recentReadings = activeSensor.map {
            bgReadingsAccessor.getLatestBgReadingSnapshots(
                limit: nil,
                fromDate: Date().addingTimeInterval(-CalibrationReadinessConstants.trendLookback),
                forSensor: $0,
                ignoreRawData: true,
                ignoreCalculatedValue: false
            )
        } ?? []
        let calibrationReadiness = CalibrationReadinessEvaluator(now: Date()).evaluate(
            hasActiveSensor: activeSensor != nil,
            recentReadings: recentReadings.map {
                CalibrationReadinessReading(timeStamp: $0.timeStamp, valueInMgDl: $0.finalValue)
            },
            noiseState: noiseState
        )

        return SensorManagementState(
            hasTransmitter: transmitter != nil,
            showsNoise: UserDefaults.standard.isMaster && activeSensor != nil,
            sensorID: activeSensor?.id,
            sensorStartDate: activeSensor?.startDate,
            bannerTitle: sensorDescription,
            dexcomConnectionMode: dexcomConnectionMode,
            statusTitle: statusTitle,
            statusColor: statusColor,
            usesNormalStatusTextColor: usesNormalStatusTextColor,
            sessionLifetimeString: sessionLifetimeString,
            sessionLifetimeColor: sessionLifetimeColor,
            sensorDetailsMessage: sensorDetailsMessage,
            sensorInformationRows: sensorInformationRows,
            startDateString: startDate?.toStringInUserLocale(timeStyle: .short, dateStyle: .short) ?? nilString,
            secondarySessionTitle: secondarySessionTitle,
            secondarySessionValue: secondarySessionValue,
            secondarySessionColor: secondarySessionColor,
            remainingString: displayRemainingString,
            remainingColor: remainingColor,
            noiseMeasurementsDetail: noiseMeasurementsDetail,
            expiryFooter: expiryFooter,
            showsRemainingRow: showsRemainingRow,
            canStartSensor: canManageSensor && activeSensor == nil,
            canStopSensor: canManageSensor && activeSensor != nil,
            needsSensorStartTime: transmitter?.needsSensorStartTime() ?? false,
            needsSensorStartCode: transmitter?.needsSensorStartCode() ?? false,
            shouldWarnOnLargeCalibrationStep: transmitter?.shouldWarnOnLargeCalibrationStep() ?? false,
            sensorActionNote: sensorActionNote,
            canCalibrate: canCalibrate,
            isNativeG6: transmitter is CGMG5Transmitter && transmitter?.needsSensorStartCode() == true,
            showCalibrationUnavailableRow: showCalibrationUnavailableRow,
            calibrationNote: calibrationNote,
            calibrationSummary: calibrationSummary,
            transmitterCalibrationStatus: hasCalibrationHistory ? transmitterCalibrationStatus : nil,
            hasCalibrationHistory: hasCalibrationHistory,
            shortTermNoise: activeSensor?.shortTermNoise?.doubleValue,
            longTermNoise: activeSensor?.longTermNoise?.doubleValue,
            persistentNoise: activeSensor?.id == persistentNoiseSensorID ? persistentNoise : nil,
            noiseState: noiseState,
            currentBgDisplay: activeSensor.flatMap { bgReadingsAccessor.last(forSensor: $0) }.map {
                SensorManagementEnteredBgValue(rawValue: displayEditableBgValue($0.finalValue), valueInMgDl: $0.finalValue)
            },
            calibrationReadiness: calibrationReadiness,
            allowableCalibrationBgRange: CalibrationInput.range(for: transmitter),
            currentCalibration: currentCalibration,
            calibrationHistory: calibrationHistory
        )
    }

    private func calibrationStatusText(_ status: CGMTransmitterCalibrationStatus) -> String {
        switch status {
        case .queued:
            return Texts_HomeView.sensorManagementCalibrationQueued
        case .sentAwaitingResponse:
            return Texts_HomeView.sensorManagementCalibrationSent
        case .processing:
            return Texts_HomeView.sensorManagementCalibrationProcessing
        case .completedHigh:
            return Texts_HomeView.sensorManagementCalibrationCompletedHigh
        case .completedLow:
            return Texts_HomeView.sensorManagementCalibrationCompletedLow
        case let .rejected(reason):
            return String(
                format: Texts_HomeView.sensorManagementCalibrationRejectedFormat,
                calibrationRejectionText(reason)
            )
        case .notPermitted:
            return Texts_HomeView.sensorManagementCalibrationNotPermitted
        }
    }

    private func calibrationRejectionText(_ reason: DexcomG7CalibrationRejectionReason) -> String {
        switch reason {
        case .outsideRange, .extremeOutlier:
            return Texts_HomeView.sensorManagementCalibrationRejectedRange
        case .timestampInFuture, .earlierThanSessionStart, .notInOrder, .stale:
            return Texts_HomeView.sensorManagementCalibrationRejectedTime
        case .duplicate, .alreadyEntered:
            return Texts_HomeView.sensorManagementCalibrationRejectedDuplicate
        case .disabled, .notPermitted:
            return Texts_HomeView.sensorManagementCalibrationNotPermitted
        case .calibrationBoundsFailed:
            return Texts_HomeView.sensorManagementCalibrationRejectedBounds
        case .unspecified, .unknown:
            return Texts_HomeView.sensorManagementCalibrationRejectedUnknown
        }
    }

    private func sensorInformationRows(
        activeSensor: Sensor?,
        isDexcomG6: Bool,
        dexcomG7SensorLabel: DexcomG6SensorLabel?
    ) -> [SensorManagementInformationRow] {
        if let dexcomG7SensorLabel {
            return sensorInformationRows(label: dexcomG7SensorLabel)
        }

        guard isDexcomG6, let activeSensor else { return [] }

        let origin = activeSensor.sensorSessionOrigin
        let hasStoredInformation = activeSensor.requestedSensorCode != nil
            || activeSensor.sensorLabelCode != nil
            || activeSensor.sensorLotNumber != nil
            || activeSensor.sensorSerialNumber != nil
        guard hasStoredInformation else { return [] }

        var rows: [SensorManagementInformationRow] = []
        let activeCode = activeSensor.activeSensorCode

        if let labelCode = activeSensor.sensorLabelCode {
            rows.append(.init(title: Texts_HomeView.scannedSensorLabelCode, value: labelCode))
        } else {
            let displayedCode = activeCode
                ?? (origin == .startRequested ? activeSensor.requestedSensorCode : nil)
            let value: String
            if displayedCode == "0000" {
                value = Texts_HomeView.noCodeSensorSessionValue
            } else {
                value = displayedCode ?? Texts_HomeView.sensorCodeUnknown
            }
            rows.append(.init(title: Texts_HomeView.sensorCode, value: value))
        }

        if let lotNumber = activeSensor.sensorLotNumber {
            rows.append(.init(title: Texts_HomeView.sensorLotNumber, value: lotNumber))
        }

        if let serialNumber = activeSensor.sensorSerialNumber {
            rows.append(.init(title: Texts_HomeView.sensorSerialNumber, value: serialNumber))
        }

        return rows
    }

    private func sensorInformationRows(label: DexcomG6SensorLabel) -> [SensorManagementInformationRow] {
        var rows = [
            SensorManagementInformationRow(title: Texts_HomeView.sensorCode, value: label.sensorCode)
        ]

        if !label.lotNumber.isEmpty {
            rows.append(.init(title: Texts_HomeView.sensorLotNumber, value: label.lotNumber))
        }
        if !label.serialNumber.isEmpty {
            rows.append(.init(title: Texts_HomeView.sensorSerialNumber, value: label.serialNumber))
        }
        if let manufactureDate = label.manufactureDate {
            // Keep the source calendar day when showing stored applicator metadata. These dates were decoded at
            // midnight UTC and must not move to the previous day when the phone is in a US time zone.
            rows.append(.init(
                title: Texts_HomeView.sensorManufactureDate,
                value: manufactureDate.toStringInUserLocale(timeStyle: .none, dateStyle: .short, timeZone: TimeZone(secondsFromGMT: 0))
            ))
        }
        if let expirationDate = label.expirationDate {
            rows.append(.init(
                title: Texts_HomeView.sensorExpirationDate,
                value: expirationDate.toStringInUserLocale(timeStyle: .none, dateStyle: .short, timeZone: TimeZone(secondsFromGMT: 0))
            ))
        }

        return rows
    }

}

private extension DexcomSensorStatusIndicatorColor {
    var color: Color {
        switch self {
        case .green: return Color(.systemGreen)
        case .yellow: return Color(.systemYellow)
        case .orange: return Color(.systemOrange)
        case .red: return Color(.systemRed)
        }
    }
}

// MARK: - sensitivity picker

private struct SensorNoiseSensitivitySelectionView: View {
    @State private var selectedSensitivity: SensorNoiseSensitivity

    private let initialSensitivity: SensorNoiseSensitivity
    let onSelect: (SensorNoiseSensitivity) -> Void
    @Environment(\.dismiss) private var dismiss

    /// Starts the picker on the sensitivity currently stored by the parent view.
    init(selectedSensitivity: SensorNoiseSensitivity, onSelect: @escaping (SensorNoiseSensitivity) -> Void) {
        self.initialSensitivity = selectedSensitivity
        self.onSelect = onSelect
        _selectedSensitivity = State(initialValue: selectedSensitivity)
    }

    var body: some View {
        List {
            Section {
                ForEach(SensorNoiseSensitivity.allCases, id: \.self) { sensitivity in
                    Button {
                        selectedSensitivity = sensitivity
                    } label: {
                        HStack {
                            Text(sensitivity.description)
                                .foregroundStyle(Color(.colorPrimary))

                            Spacer()

                            if selectedSensitivity == sensitivity {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.green)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text(Texts_SettingsView.sensorNoiseSensitivityFooter)
            }
        }
        .navigationTitle(Texts_SettingsView.sensorNoiseSensitivity)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(Texts_Common.Ok) {
                    onSelect(selectedSensitivity)
                    dismiss()
                }
                .tint(ConstantsAppColors.toolbarAction)
                .disabled(selectedSensitivity == initialSensitivity)
            }
        }
    }
}

/// Complete value presentation derived from the current sensor and transmitter.
private struct SensorManagementState {
    let hasTransmitter: Bool
    let showsNoise: Bool
    let sensorID: String?
    let sensorStartDate: Date?
    let bannerTitle: String
    let dexcomConnectionMode: DexcomConnectionMode?
    let statusTitle: String
    let statusColor: Color
    let usesNormalStatusTextColor: Bool
    let sessionLifetimeString: String
    let sessionLifetimeColor: Color
    let sensorDetailsMessage: String
    let sensorInformationRows: [SensorManagementInformationRow]
    let startDateString: String
    let secondarySessionTitle: String
    let secondarySessionValue: String
    let secondarySessionColor: Color
    let remainingString: String
    let remainingColor: Color
    let noiseMeasurementsDetail: String?
    let expiryFooter: String?
    let showsRemainingRow: Bool
    let canStartSensor: Bool
    let canStopSensor: Bool
    let needsSensorStartTime: Bool
    let needsSensorStartCode: Bool
    let shouldWarnOnLargeCalibrationStep: Bool
    let sensorActionNote: String?
    let canCalibrate: Bool
    let isNativeG6: Bool

    var canEnterCalibration: Bool {
        DexcomG6InitialCalibrationPolicy.canEnterCalibration(
            canCalibrate: canCalibrate, hasReading: currentBgDisplay != nil, isNativeG6: isNativeG6
        )
    }
    let showCalibrationUnavailableRow: Bool
    let calibrationNote: String?
    let calibrationSummary: String
    let transmitterCalibrationStatus: CGMTransmitterCalibrationStatus?
    let hasCalibrationHistory: Bool
    let shortTermNoise: Double?
    let longTermNoise: Double?
    let persistentNoise: Double?
    let noiseState: SensorNoiseState
    let currentBgDisplay: SensorManagementEnteredBgValue?
    let calibrationReadiness: CalibrationReadiness
    let allowableCalibrationBgRange: ClosedRange<Double>
    let currentCalibration: SensorManagementCalibrationDisplay?
    let calibrationHistory: [SensorManagementCalibrationDisplay]
}

private struct SensorManagementInformationRow: Identifiable {
    let title: String
    let value: String

    var id: String { title }
}

/// Presents the optional Dexcom G6 label and session metadata outside the main summary.
private struct SensorInformationView: View {
    let rows: [SensorManagementInformationRow]

    var body: some View {
        List {
            Section {
                ForEach(rows) { informationRow in
                    HStack {
                        Text(informationRow.title)
                            .foregroundStyle(Color(.colorPrimary))

                        Spacer()

                        Text(informationRow.value)
                            .foregroundStyle(Color(.colorSecondary))
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
        .ipadReadableContentWidth(860)
        .navigationTitle(Texts_HomeView.sensorInformationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }
}
