//
//  BluetoothPeripheralDetailView.swift
//  xdrip
//
//  Created by Paul Plant on 19/6/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// Native detail screen for an existing or newly configured Bluetooth peripheral.
struct BluetoothPeripheralDetailView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var state: BluetoothPeripheralDetailState
    let watchManager: WatchManager?

    var body: some View {
        let directWatch = state.directWatchSetup(using: watchManager)
        let readingStatus = directWatch?.readingStatus
        let watchConnection = if case .singleLink? = directWatch?.link, let readingStatus {
            BluetoothPeripheralWatchStatus(readingStatus.at(.now))
        } else {
            nil as BluetoothPeripheralWatchStatus?
        }
        List {
            // The connection banner identifies this section for every peripheral type.
            Section {
                if let watchConnection, let readingStatus {
                    TimelineView(.periodic(from: .now, by: 10)) { timeline in
                        let status = BluetoothPeripheralWatchStatus(readingStatus.at(timeline.date)) ?? watchConnection
                        BluetoothConnectionStatusRow(
                            title: status.fullStatusText, antenna: ConstantsDirectWatch.watchSymbol,
                            tint: ConstantsDirectWatch.statusColor(for: status.readingStatus), elapsed: nil
                        )
                    }
                    .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                } else {
                    BluetoothPeripheralStatusBannerView(state: state)
                        .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                        .listRowBackground(state.bluetoothAccessIsBlocked ? ConstantsUI.warningSectionBackgroundColor : state.connectionStatus.rowBackgroundColor)
                }

                if watchConnection == nil && !state.bluetoothAccessIsBlocked {
                    Button(action: state.connectButtonTapped) {
                        Text(state.connectButtonTitle)
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(connectButtonTint)
                    .disabled(!state.connectButtonIsEnabled)
                    .listRowInsets(ConstantsUI.bluetoothPeripheralStatusButtonRowInsets)
                    .listRowBackground(state.connectionStatus.rowBackgroundColor)
                }
            } footer: {
                if let watchConnection {
                    if watchConnection.readingStatus != .connecting {
                        Text(TextsDirectWatch.switchToPhoneForConnection)
                            .foregroundStyle(ConstantsUI.listSectionFooterTextColor)
                            .padding(.bottom, ConstantsUI.listSectionFooterBottomPadding)
                    }
                } else if let statusFooterText = state.statusFooterText {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if let statusFooterSystemImage = state.statusFooterSystemImage {
                            Image(systemName: statusFooterSystemImage)
                                .foregroundStyle(state.statusFooterSymbolColor)
                        }

                        if let readingStatus, readingStatus.isEnabled() {
                            TimelineView(.periodic(from: .now, by: 10)) { timeline in
                                let watchStatus = readingStatus.at(timeline.date)
                                Image(systemName: ConstantsDirectWatch.watchSymbol)
                                    .foregroundStyle(ConstantsDirectWatch.statusColor(for: watchStatus))
                                    .accessibilityLabel(watchStatus.title)
                            }
                        }

                        Text(statusFooterText)
                    }
                        .foregroundStyle(state.statusFooterIsWarning ? Color(.systemRed) : ConstantsUI.listSectionFooterTextColor)
                        .padding(.bottom, ConstantsUI.listSectionFooterBottomPadding)
                }
            }

            ForEach(state.sections) { section in
                Section {
                    ForEach(section.rows) { row in
                        if watchConnection == nil || !row.showsPhoneConnectionDiagnostic {
                            BluetoothPeripheralDetailRowView(row: row)
                        }
                    }
                    if let directWatch, section.id == directWatch.sectionID, let link = directWatch.link {
                        NavigationLink {
                            switch link {
                            case let .dualLink(context, diagnostics):
                                DirectWatchDualLinkSetupView(context: context, diagnostics: diagnostics)
                            case let .singleLink(readStatus, updateStandby, handoff, liveControls):
                                DirectWatchSingleLinkSetupView(
                                    readStatus: readStatus, updateStandby: updateStandby, handoff: handoff, liveControls: liveControls
                                )
                            }
                        } label: {
                            if let readingStatus {
                                directWatchReadingStatusLabel(readingStatus)
                            } else {
                                Text(TextsDirectWatch.title)
                            }
                        }
                    }
                } header: {
                    BluetoothPeripheralDetailSectionHeaderView(section: section)
                } footer: {
                    if !section.footerLines.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(section.footerLines) { footerLine in
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Image(systemName: footerLine.systemImage)
                                        .foregroundStyle(footerLine.symbolColor)
                                    Text(footerLine.text)
                                }
                                .foregroundStyle(footerLine.isActive ? ConstantsUI.listSectionFooterTextColor : Color(.colorTertiary))
                            }
                        }
                        .padding(.bottom, ConstantsUI.listSectionFooterBottomPadding)
                    } else if let footer = section.footer {
                        Text(footer)
                            .foregroundStyle(ConstantsUI.listSectionFooterTextColor)
                            .padding(.bottom, ConstantsUI.listSectionFooterBottomPadding)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(state.screenTitle)
        .navigationBarTitleDisplayMode(.large)
        .colorScheme(.dark)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                OnlineHelpButton(topic: state.onlineHelpTopic)

                if state.canDeletePeripheral {
                    Button(action: state.deleteButtonTapped) {
                        Image(systemName: "trash")
                    }
                    .tint(ConstantsAppColors.toolbarDestructiveAction)
                }
            }
        }
        .alert(item: $state.pendingAlert, content: makeAlert)
        .onAppear {
            state.start()
            state.setSignalStrengthVisible(true)
        }
        .onDisappear { state.setSignalStrengthVisible(false) }
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.changed)) { _ in
            state.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.statusChanged)) { _ in
            if directWatch?.readingStatus != nil { state.refresh() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                state.refresh()
            }
            state.updateSignalStrengthPolling(active: phase == .active)
        }
        .frame(maxWidth: UIDevice.current.userInterfaceIdiom == .pad ? 780 : .infinity)
        .frame(maxWidth: .infinity)
    }

    @MainActor private func directWatchReadingStatusLabel(_ readingStatus: DirectWatchDetailSetup.ReadingStatus) -> some View {
        HStack {
            Text(TextsDirectWatch.title)
            Spacer()
            if readingStatus.isEnabled() {
                TimelineView(.periodic(from: .now, by: 10)) { timeline in
                    let watchStatus = readingStatus.at(timeline.date)
                    HStack(spacing: 7) {
                        Image(systemName: ConstantsDirectWatch.watchSymbol)
                            .font(.system(size: 16))
                            .foregroundStyle(ConstantsDirectWatch.statusColor(for: watchStatus))
                        Text(Texts_Common.enabled)
                            .foregroundStyle(ConstantsAppColors.rowDetailText)
                    }
                    .accessibilityLabel("\(Texts_Common.enabled), \(watchStatus.title)")
                }
            } else {
                Text(Texts_Common.disabled)
                    .foregroundStyle(ConstantsAppColors.rowDetailText)
            }
        }
    }

    private var connectButtonTint: Color {
        state.connectButtonTintColor.color
    }

    private func makeAlert(_ alert: BluetoothPeripheralDetailAlert) -> Alert {
        if let primaryAction = alert.primaryAction {
            let primaryTitle = alert.primaryButtonTitle ?? Texts_Common.Ok

            if let secondaryTitle = alert.secondaryButtonTitle {
                return Alert(
                    title: Text(alert.title),
                    message: Text(alert.message),
                    primaryButton: .default(Text(primaryTitle)) {
                        primaryAction()
                        state.pendingAlert = nil
                    },
                    secondaryButton: .cancel(Text(secondaryTitle)) {
                        alert.secondaryAction?()
                        state.pendingAlert = nil
                    }
                )
            }

            return Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text(primaryTitle)) {
                    primaryAction()
                    state.pendingAlert = nil
                }
            )
        }

        return Alert(
            title: Text(alert.title),
            message: Text(alert.message),
            dismissButton: .default(Text(Texts_Common.Ok)) {
                alert.secondaryAction?()
                state.pendingAlert = nil
            }
        )
    }
}

// Shared by the parent banner and signal screen so connection symbols and colours stay consistent.
extension BluetoothPeripheralDisplayStatus {
    var tintColor: Color {
        switch self {
        case .notScanning:
            return Color(.colorTertiary)
        case .discovering, .connecting, .reconnecting:
            return Color(.systemYellow)
        case .waitingForNextReading, .connected:
            return .green
        }
    }

    var rowBackgroundColor: Color {
        switch self {
        case .notScanning:
            return Color(.secondarySystemGroupedBackground)
        case .discovering, .connecting, .reconnecting:
            return ConstantsUI.connectingRowBackgroundColor
        case .waitingForNextReading, .connected:
            return ConstantsUI.activeRowBackgroundColor
        }
    }

    var antennaSystemImage: String {
        switch self {
        case .notScanning:
            return "antenna.radiowaves.left.and.right.slash"
        case .discovering, .connecting, .reconnecting, .waitingForNextReading, .connected:
            return "antenna.radiowaves.left.and.right"
        }
    }
}

private extension BluetoothPeripheralConnectButtonTintColor {
    var color: Color {
        switch self {
        case .disabledGray:
            return Color(.systemGray)
        case .neutral:
            return Color(.systemGray2)
        case .green:
            return .green
        case .blue:
            return .blue
        case .red:
            return .red
        }
    }
}

/// Current scan or connection state shown above the detail sections.
private struct BluetoothPeripheralStatusBannerView: View {
    @ObservedObject var state: BluetoothPeripheralDetailState

    var body: some View {
        if state.bluetoothAccessIsBlocked {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(.systemRed))
                    .accessibilityHidden(true)
                Text(Texts_BluetoothPeripheralView.bluetoothAccessNotEnabled)
                    .font(.headline)
            }
            .foregroundStyle(Color(.colorPrimary))
            .padding(.vertical, 3)
        } else {
            BluetoothConnectionStatusRow(
                title: state.connectionStatus.fullStatusText, antenna: state.connectionStatus.antennaSystemImage,
                tint: state.connectionStatus.tintColor, elapsed: state.connectionWaitStartedAt.map { Text($0, style: .timer) }
            )
        }
    }
}

/// Section title and optional transmitter status indicator.
private struct BluetoothPeripheralDetailSectionHeaderView: View {
    let section: BluetoothPeripheralDetailSection

    var body: some View {
        if section.title != nil || section.headerDetail != nil || section.headerSymbol != nil {
            HStack {
                if let title = section.title {
                    Text(title)
                        .foregroundStyle(ConstantsUI.tableViewHeaderTextColor)
                }

                Spacer()

                HStack(spacing: 4) {
                    if let headerDetail = section.headerDetail {
                        Text(headerDetail)
                            .foregroundStyle(ConstantsUI.tableViewHeaderTextColor)
                    }

                    if let headerSymbol = section.headerSymbol {
                        Image(systemName: headerSymbol.systemName)
                            .foregroundStyle(headerSymbol.color)
                            .imageScale(.medium)
                    }
                }
            }
        }
    }
}

/// Native text-entry destination requested by a peripheral detail row.
struct BluetoothPeripheralTextEntryView: View {
    let textEntry: BluetoothPeripheralTextEntry
    let close: () -> Void

    @State private var text: String
    @State private var validationMessage: String?
    @State private var hasSubmitted = false
    @State private var showsNearbyDevices = true
    @State private var pendingNearbyDevice: NearbyBluetoothDevices.Device?

    init(textEntry: BluetoothPeripheralTextEntry, close: @escaping () -> Void) {
        self.textEntry = textEntry
        self.close = close
        _text = State(initialValue: textEntry.text ?? "")
    }

    var body: some View {
        Form {
            if textEntry.nearbyDevicePicker != nil {
                Section {
                    Picker(Texts_BluetoothPeripheralView.addHeartbeat, selection: $showsNearbyDevices) {
                        Text(Texts_BluetoothPeripheralView.nearbyDevices).tag(true)
                        Text(Texts_BluetoothPeripheralView.manualDeviceEntry).tag(false)
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                } footer: {
                    if let message = textEntry.message {
                        Text(message)
                    }
                }
            } else if let message = textEntry.message {
                Section {
                    Text(message)
                        .foregroundStyle(Color(.colorSecondary))
                }
            }

            // The scanner belongs to this tab and is released when leaving it.
            if showsNearbyDevices, let picker = textEntry.nearbyDevicePicker {
                NearbyBluetoothDevicesSection(excludedIDs: picker.excludedIDs) { device in
                    guard !hasSubmitted, pendingNearbyDevice == nil else { return }

                    pendingNearbyDevice = device
                }
            } else {
                Section {
                    TextField(textEntry.placeholder ?? "", text: $text)
                        .keyboardType(textEntry.keyboardType)
                        .textInputAutocapitalization(textEntry.textInputAutocapitalization)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(submit)
                }

                if let validationMessage {
                    Section {
                        Text(validationMessage)
                            .foregroundStyle(Color.red)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(textEntry.title ?? "")
        .navigationBarTitleDisplayMode(.large)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(textEntry.cancelTitle, action: close)
                    .foregroundStyle(ConstantsAppColors.toolbarNeutralAction)
            }

            if textEntry.nearbyDevicePicker == nil || !showsNearbyDevices {
                ToolbarItem(placement: .confirmationAction) {
                    Button(textEntry.actionTitle, action: submit)
                        .tint(ConstantsAppColors.toolbarAction)
                        .disabled(!actionIsEnabled || hasSubmitted)
                }
            }
        }
        .modifier(ActionAlert(
            title: pendingNearbyDevice.map { Texts_BluetoothPeripheralView.connectToNearbyDevice(named: $0.name) },
            dismiss: { pendingNearbyDevice = nil }
        ) {
            ActionAlertButton(title: Texts_Common.Cancel, role: .cancel) { pendingNearbyDevice = nil }
            ActionAlertButton(title: Texts_BluetoothPeripheralView.connect) {
                guard !hasSubmitted, let device = pendingNearbyDevice, let picker = textEntry.nearbyDevicePicker else { return }

                // Keep the selected UUID even if the scan results change while the alert is open.
                hasSubmitted = true
                pendingNearbyDevice = nil
                picker.onPick(device)
                close()
            }
        })
        .colorScheme(.dark)
    }

    private var actionIsEnabled: Bool {
        textEntry.actionIsEnabled?(text) ?? true
    }

    private func submit() {
        guard actionIsEnabled, !hasSubmitted else { return }

        if let validationMessage = textEntry.inputValidator?(text) {
            self.validationMessage = validationMessage
            return
        }

        // Ignore another tap while the next screen is opening.
        hasSubmitted = true
        textEntry.actionHandler(text)
        if textEntry.dismissAfterSubmit {
            close()
        }
    }
}

/// Native selection destination requested by a peripheral detail row.
struct BluetoothPeripheralSelectionListView: View {
    @State private var selectedRow: Int

    let selectionList: BluetoothPeripheralSelectionList
    let close: () -> Void
    private let initialSelectedRow: Int

    init(selectionList: BluetoothPeripheralSelectionList, close: @escaping () -> Void) {
        self.selectionList = selectionList
        self.close = close
        let initialSelectedRow = selectionList.selectedRow ?? 0
        self.initialSelectedRow = initialSelectedRow
        _selectedRow = State(initialValue: initialSelectedRow)
    }

    var body: some View {
        List {
            if let explanation = selectionList.explanation {
                Section {
                    Text(explanation)
                        .foregroundStyle(Color(.secondaryLabel))
                }
            }

            Section {
                ForEach(Array(selectionList.data.enumerated()), id: \.offset) { index, title in
                    Button {
                        select(index: index)
                    } label: {
                        HStack {
                            optionTitle(title)
                                .foregroundStyle(Color(.colorPrimary))

                            Spacer()

                            if index == selectedRow {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(ConstantsUI.plusButtonColor)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(selectionList.title)
        .navigationBarTitleDisplayMode(.large)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(Texts_Common.Cancel, action: close)
                    .foregroundStyle(ConstantsAppColors.toolbarNeutralAction)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(Texts_Common.Ok, action: confirmSelection)
                    .tint(ConstantsAppColors.toolbarAction)
                    .disabled(selectedRow == initialSelectedRow)
            }
        }
        .colorScheme(.dark)
    }

    private func select(index: Int) {
        selectedRow = index
    }

    @ViewBuilder
    private func optionTitle(_ title: String) -> some View {
        if selectionList.emphasizesParenthesizedSuffix,
           let suffixRange = parenthesizedSuffixRange(in: title) {
            Text(String(title[..<suffixRange.lowerBound]))
                + Text(String(title[suffixRange])).bold()
        } else {
            Text(title)
        }
    }

    private func parenthesizedSuffixRange(in title: String) -> Range<String.Index>? {
        if title.hasSuffix(")"), let range = title.range(of: " (", options: .backwards) {
            return title.index(after: range.lowerBound)..<title.endIndex
        }
        if title.hasSuffix("）"), let range = title.range(of: "（", options: .backwards) {
            return range.lowerBound..<title.endIndex
        }
        return nil
    }

    private func confirmSelection() {
        guard selectedRow != initialSelectedRow else { return }
        selectionList.actionHandler(selectedRow)
        close()
    }
}

/// Renders the action, toggle, text, selection or information represented by one row model.
private struct BluetoothPeripheralDetailRowView: View {
    let row: BluetoothPeripheralDetailRow

    var body: some View {
        if let toggle = row.toggle {
            HStack(spacing: 12) {
                Text(row.title)
                    .foregroundStyle(row.isEnabled ? Color(.colorPrimary) : Color.gray)

                Spacer(minLength: 12)

                if let detailSymbol = row.detailSymbol {
                    Image(systemName: detailSymbol.systemName)
                        .foregroundStyle(row.isEnabled ? detailSymbol.color : .gray)
                        .imageScale(.medium)
                }

                Toggle("", isOn: Binding(get: {
                    toggle.isOn
                }, set: toggle.setValue))
                .labelsHidden()
            }
            .disabled(!row.isEnabled)
        } else if let action = row.action, row.isEnabled {
            Button(action: action) {
                BluetoothPeripheralSettingsRow(
                    title: row.title,
                    detail: row.detail,
                    detailIndicator: row.detailIndicator,
                    detailSymbol: row.detailSymbol,
                    detailLineLimit: row.detailLineLimit,
                    showsDisclosure: row.showsDisclosure,
                    isEnabled: row.isEnabled
                )
            }
            .buttonStyle(.plain)
        } else {
            BluetoothPeripheralSettingsRow(
                title: row.title,
                detail: row.detail,
                detailIndicator: row.detailIndicator,
                detailSymbol: row.detailSymbol,
                detailLineLimit: row.detailLineLimit,
                showsDisclosure: false,
                isEnabled: row.isEnabled
            )
        }
    }
}
