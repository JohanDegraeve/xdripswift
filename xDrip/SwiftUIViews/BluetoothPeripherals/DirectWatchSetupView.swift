//
//  DirectWatchSetupView.swift
//  xDrip
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// The phone setup view renders these choices and supplies current sensor/settings values at Add time.
struct DirectWatchSetupContext {
    struct Confirmation {
        let title: String
        let message: String
        let actionTitle: String
    }

    struct Option: Identifiable {
        let id: Int
        let title: String
        let detail: String
        let isAvailable: Bool
        let confirmation: Confirmation?
    }

    let options: [Option]
    let defaultOption: Int
    let optionsTitle: String
    let optionsAdvice: String
    let pairingGuidance: String
    let uploadServices: Set<DirectWatchUploadService>
    let unavailableReason: String?
    let missingSensorReason: String
    let noOptionReason: String
    let savedOption: (DirectWatchConfiguration?) -> Option?
    let addConnection: (Int, Date, Bool, Double, Double) -> Bool

    func canAdd(option: Int, activeSensorStart: Date?) -> Bool {
        options.contains { $0.id == option && $0.isAvailable } && unavailableReason == nil && activeSensorStart != nil
    }

    func addUnavailableReason(activeSensorStart: Date?) -> String? {
        if let unavailableReason { return unavailableReason }
        if activeSensorStart == nil { return missingSensorReason }
        return options.contains(where: \.isAvailable) ? nil : noOptionReason
    }
}

struct DirectWatchLogsStatus {
    let receivedAt: Date?
    let waiting: Bool
    let failed: Bool
    let canRequest: Bool
    let highlightReceipt: Bool
    let shareURL: URL?
}

struct DirectWatchSingleLinkSetupView: View {
    typealias Status = (policy: DirectWatchSingleLinkPolicy.PhoneStatus, canExchange: Bool)

    let readStatus: @MainActor () -> Status
    let updateStandby: @MainActor (DirectWatchSingleLinkPolicy.StandbyAction) async throws -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var displayedStatus: Status?
    @State private var standbyAction: DirectWatchSingleLinkPolicy.StandbyAction?
    @State private var failedStandbyAction: DirectWatchSingleLinkPolicy.StandbyAction?

    var body: some View {
        let (status, canExchange) = displayedStatus ?? readStatus()
        Form {
            let banner = DirectWatchLinkStateBanner(title: status.phase.bannerTitle)
            Section {
                banner
                    .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                    .listRowBackground(banner.rowBackgroundColor)
            } footer: {
                if let phase = status.phase.bannerPhase { Text(phase) }
            }
            if !status.isPrepared {
                DirectWatchSetupIntro()
                Section {
                    DirectWatchAddConnectionButton(waiting: standbyAction == .prepare) { changeStandby(.prepare) }
                    .disabled(!canExchange || !status.canPrepare || standbyAction != nil)
                } footer: {
                    if failedStandbyAction == .prepare { Text(TextsDirectWatch.standbyUnconfirmed) }
                    else if !canExchange { Text(TextsDirectWatch.openForStatus) }
                }
            }
            if status.isPrepared {
                Section {
                    Button(standbyAction == .remove ? TextsDirectWatch.connecting : TextsDirectWatch.removeConnection, role: .destructive) {
                        changeStandby(.remove)
                    }
                    .disabled(!canExchange || !status.canRemove || standbyAction != nil)
                } footer: {
                    if failedStandbyAction == .remove { Text(TextsDirectWatch.standbyRemovalUnconfirmed) }
                    else if !canExchange { Text(TextsDirectWatch.openForStatus) }
                }
            }
        }
        .directWatchSetupFormStyle()
        .onAppear(perform: refreshStatus)
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.statusChanged).receive(on: DispatchQueue.main)) { _ in refreshStatus() }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in refreshStatus() }
        .onReceive(UserDefaults.standard.publisher(for: \.activeSensorStartDate).receive(on: DispatchQueue.main)) { _ in refreshStatus() }
        .onReceive(UserDefaults.standard.publisher(for: \.isMaster).receive(on: DispatchQueue.main)) { _ in refreshStatus() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { refreshStatus() }
        }
    }

    private func refreshStatus() {
        displayedStatus = readStatus()
    }

    private func changeStandby(_ requested: DirectWatchSingleLinkPolicy.StandbyAction) {
        standbyAction = requested
        failedStandbyAction = nil
        Task { @MainActor in
            defer {
                standbyAction = nil
                refreshStatus()
            }
            do { try await updateStandby(requested) }
            catch { failedStandbyAction = requested }
        }
    }
}

private extension DirectWatchSingleLinkPolicy.PhonePhaseStatus {
    var bannerTitle: String {
        switch self {
        case .noConnection: BluetoothPeripheralDisplayStatus.notScanning.fullStatusText
        default: title
        }
    }

    var bannerPhase: String? {
        switch self {
        case .noConnection: TextsDirectWatch.collectionInactive
        case .standby: TextsDirectWatch.phoneOwnsCollection
        default: nil
        }
    }

    var title: String {
        switch self {
        case .noConnection: TextsDirectWatch.noConnection
        case .preparingStandby: TextsDirectWatch.preparingStandby
        case .standby: TextsDirectWatch.standby
        }
    }

}

private struct DirectWatchSetupIntro: View {
    var body: some View {
        Section { Text(TextsDirectWatch.intro) } footer: { Text(TextsDirectWatch.backgroundAdvice) }
    }
}

private struct DirectWatchAddConnectionButton: View {
    var waiting = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(waiting ? TextsDirectWatch.connecting : TextsDirectWatch.addConnection)
                .font(.headline)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }
}

struct DirectWatchDualLinkSetupView: View {
    struct Diagnostics {
        let isWatchCollectionActive: () -> Bool
        let isPhonePaused: () -> Bool
        let setPhonePaused: (Bool) -> Void
    }

    let context: DirectWatchSetupContext
    let diagnostics: Diagnostics
    @State private var selectedOption: Int?
    @State private var configuration: DirectWatchConfiguration?
    @State private var pendingConfirmation: DirectWatchSetupContext.Confirmation?
    @State private var showPairingGuidance = false
    @State private var unavailableReason: String?
    @State private var statusNow = Date()
    @State private var watchPaused = false
    @State private var cloudUploadEnabled = false
    @State private var showActivationAdvice = false
    @State private var lastConnectedAt: Date?
    @State private var lastCollectedAt: Date?

    private var savedOption: DirectWatchSetupContext.Option? { context.savedOption(configuration) }
    private var enabled: Bool { savedOption != nil }
    private var canAdd: Bool {
        guard let selectedOption else { return false }
        return context.canAdd(option: selectedOption, activeSensorStart: UserDefaults.standard.activeSensorStartDate)
    }

    var body: some View {
        Form {
            Section {
                statusBanner
                    .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                    .listRowBackground(statusBanner.rowBackgroundColor)
            }

            if enabled {
                Section {
                    DirectWatchCollectionControlButton(isPaused: watchPaused) {
                        DirectWatchSettings.pauseWatch(!watchPaused)
                        reload()
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }

            if !enabled { DirectWatchSetupIntro() }

            optionSelectionSection

            if !enabled {
                Section {
                    DirectWatchAddConnectionButton {
                        if let confirmation = context.options.first(where: { $0.id == selectedOption })?.confirmation {
                            pendingConfirmation = confirmation
                        } else { enable() }
                    }
                    .disabled(!canAdd)
                } footer: {
                    if let reason = context.addUnavailableReason(activeSensorStart: UserDefaults.standard.activeSensorStartDate) {
                        Text(reason)
                    }
                }
            }

            if enabled {
                DirectWatchUploadReadingsSection(
                    enabled: Binding(get: { cloudUploadEnabled }, set: {
                        UserDefaults.standard.set($0, forKey: DirectWatchUploadSettings.enabledKey)
                        if $0 { UserDefaults.standard.set(Date(), forKey: DirectWatchUploadSettings.enabledSinceKey) }
                        NotificationCenter.default.post(name: DirectWatchUploadSettings.changed, object: nil)
                        reload()
                    }),
                    rows: {
                        WatchManager.directWatchUploadRows(for: context.uploadServices, isPaused: watchPaused,
                                                           isAvailable: unavailableReason == nil)
                    }
                )
            }

            Section {
                NavigationLink(TextsDirectWatch.testingLogs) {
                    DirectWatchDualLinkToolsView(diagnostics: diagnostics)
                }
            }

            if enabled {
                Section {
                    Button(TextsDirectWatch.removeConnection, role: .destructive) {
                        DirectWatchSettings.removeConnection()
                        reload()
                    }
                }
            }
        }
        .directWatchSetupFormStyle()
        .onAppear {
            reload()
            selectedOption = savedOption?.id ?? context.defaultOption
        }
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.changed)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.statusChanged)) { _ in reload() }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in reload() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { statusNow = $0 }
        .alert(TextsDirectWatch.title, isPresented: $showActivationAdvice) {
            Button(Texts_Common.Ok, role: .cancel) { showPairingGuidance = true }
        } message: {
            Text(TextsDirectWatch.activationAdvice)
        }
        .alert(TextsDirectWatch.added, isPresented: $showPairingGuidance) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            Text(context.pairingGuidance)
        }
        .alert(pendingConfirmation?.title ?? "", isPresented: Binding(
            get: { pendingConfirmation != nil }, set: { if !$0 { pendingConfirmation = nil } }
        ), presenting: pendingConfirmation) { confirmation in
            Button(TextsDirectWatch.cancel, role: .cancel) {}
            Button(confirmation.actionTitle) { enable() }
        } message: { confirmation in
            Text(confirmation.message)
        }
    }

    private var optionSelectionSection: some View {
        Section {
            if let savedOption {
                DirectWatchSetupOptionRow(option: savedOption, selectedOption: $selectedOption, isConfigured: true)
            } else {
                ForEach(context.options) { option in
                    DirectWatchSetupOptionRow(option: option, selectedOption: $selectedOption, isConfigured: false)
                }
            }
        } header: {
            Text(context.optionsTitle)
        } footer: {
            if !enabled { Text(context.optionsAdvice) }
        }
    }

    // The glucose clock controls status, while resume/connection time controls the counter.
    private var statusBanner: DirectWatchStatusBanner {
        let reading = lastCollectedAt.flatMap { date in
            date >= (configuration?.sensorStartDate ?? .distantFuture) ? date : nil
        }
        return DirectWatchStatusBanner(isConfigured: enabled, isSuspended: unavailableReason != nil, isPaused: watchPaused,
                                       latestReadingAt: reading, lastConnectedAt: lastConnectedAt,
                                       resumedAt: DirectWatchSettings.collectionControl?.resumedAt(for: configuration?.connectionIdentity),
                                       pausedAt: watchPaused ? DirectWatchSettings.collectionControl?.changedAt : nil, now: statusNow)
    }

    private func reload() {
        DirectWatchCompatibility.migrateSettings()
        statusNow = Date()
        lastConnectedAt = UserDefaults.standard.object(forKey: DirectWatchSettings.lastConnectedDateKey) as? Date
        lastCollectedAt = UserDefaults.standard.object(forKey: DirectWatchSettings.lastCollectedDateKey) as? Date
        unavailableReason = UserDefaults.standard.string(forKey: DirectWatchSettings.unavailableReasonKey)
        configuration = DirectWatchSettings.configuration
        cloudUploadEnabled = UserDefaults.standard.bool(forKey: DirectWatchUploadSettings.enabledKey)
        watchPaused = enabled && DirectWatchSettings.watchIsPaused
        if let savedOption { selectedOption = savedOption.id }
    }

    private func enable() {
        guard let start = UserDefaults.standard.activeSensorStartDate, let selectedOption, canAdd,
              context.addConnection(
                selectedOption, start, UserDefaults.standard.bloodGlucoseUnitIsMgDl,
                UserDefaults.standard.lowMarkValue, UserDefaults.standard.highMarkValue
              ) else { return }
        showActivationAdvice = true
        reload()
    }
}

private struct DirectWatchUploadReadingsSection: View {
    let enabled: Binding<Bool>
    let rows: () -> [DirectWatchUploadRow]

    var body: some View {
        Section {
            Toggle(TextsDirectWatch.cloudUpload, isOn: enabled)
            if enabled.wrappedValue {
                ForEach(rows()) { row in providerRow(row) }
            }
        } header: {
            Label(TextsDirectWatch.uploadReadings, systemImage: "icloud.and.arrow.up")
        } footer: {
            Text(TextsDirectWatch.cloudUploadAdvice)
        }
    }

    private func providerRow(_ row: DirectWatchUploadRow) -> some View {
        let active = row.status == .enabled
        let detail = active ? Texts_Common.enabled : row.status == .paused ? TextsDirectWatch.pausedShort : Texts_Common.disabled
        return HStack(spacing: 8) {
            Text(row.title)
            Spacer()
            SettingsIndicatorView(indicator: SettingsIndicator(color: active ? .green : .gray, accessibilityLabel: detail))
            Text(detail)
                .foregroundStyle(active ? ConstantsAppColors.rowDetailText : ConstantsAppColors.disabledText)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    func directWatchSetupFormStyle() -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(ConstantsUI.listBackGroundColor)
            .colorScheme(.dark)
            .navigationTitle(TextsDirectWatch.title)
            .navigationBarTitleDisplayMode(.large)
            .onlineHelp(.directToWatch)
    }
}

private struct DirectWatchSetupOptionRow: View {
    let option: DirectWatchSetupContext.Option
    @Binding var selectedOption: Int?
    let isConfigured: Bool

    private var isSelected: Bool { selectedOption == option.id }

    @ViewBuilder
    var body: some View {
        if isConfigured {
            row.accessibilityLabel(String(format: TextsDirectWatch.selectedFormat, option.title))
        } else {
            let description = option.title.appending(", ").appending(option.detail)
            let accessibilityLabel = isSelected && option.isAvailable
                ? String(format: TextsDirectWatch.selectedFormat, description) : description
            Button(action: { selectedOption = option.id }) { row }
                .buttonStyle(.plain)
                .disabled(!option.isAvailable)
                .accessibilityLabel(accessibilityLabel)
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(option.title)
                    .foregroundStyle(option.isAvailable ? Color.primary : Color.secondary)
                if !isConfigured {
                    Text(option.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if isConfigured {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Image(systemName: option.isAvailable ? (isSelected ? "checkmark.circle.fill" : "circle") : "minus")
                    .foregroundStyle(option.isAvailable && isSelected ? Color.green : Color.secondary)
            }
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

private struct DirectWatchDualLinkToolsView: View {
    let diagnostics: DirectWatchDualLinkSetupView.Diagnostics
    @State private var watchStatus = TextsDirectWatch.openForStatus
    @State private var watchStatusDate: Date?
    @State private var phonePaused = false
    @State private var readingSyncBlocked = false
    @State private var hasLogs = false
    @State private var lastLogsReceivedAt: Date?
    @State private var waitingForLogs = false
    @State private var logsFailed = false
    @State private var requestThrottled = false
    @State private var highlightedReceipt: Date?

    private var watchCollectionIsActive: Bool {
        diagnostics.isWatchCollectionActive()
    }

    var body: some View {
        DirectWatchConnectionToolsForm(
            watchStatus: watchStatus, watchStatusDate: watchStatusDate,
            phoneCollectionDisabled: Binding(get: { phonePaused }, set: {
                diagnostics.setPhonePaused($0)
                reload()
            }), canChangePhoneCollection: watchCollectionIsActive,
            phoneCollectionAdvice: TextsDirectWatch.phoneCollectionAdvice, checkingPhoneRelease: false,
            readingSyncBlocked: Binding(get: { readingSyncBlocked }, set: {
                DirectWatchSettings.blockReadingImport($0)
                reload()
            }), canChangeSync: watchCollectionIsActive, syncAdvice: TextsDirectWatch.blockPhoneSyncAdvice,
            logs: .init(receivedAt: lastLogsReceivedAt, waiting: waitingForLogs, failed: logsFailed,
                        canRequest: !requestThrottled, highlightReceipt: highlightedReceipt != nil,
                        shareURL: hasLogs ? DirectWatchSettings.receivedLogURL : nil),
            requestLogs: {
                requestThrottled = true
                waitingForLogs = true
                logsFailed = false
                NotificationCenter.default.post(name: DirectWatchSettings.requestLogs, object: nil)
            }
        )
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.changed)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.statusChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: DirectWatchSettings.logsChanged)) { _ in
            let previous = lastLogsReceivedAt
            reload()
            if let receivedAt = lastLogsReceivedAt, receivedAt != previous {
                highlightedReceipt = receivedAt
            }
        }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in reload() }
        .task(id: requestThrottled) {
            guard requestThrottled else { return }
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                requestThrottled = false
            } catch { }
        }
        .task(id: highlightedReceipt) {
            guard highlightedReceipt != nil else { return }
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                highlightedReceipt = nil
            } catch { }
        }
    }

    private func reload() {
        readingSyncBlocked = DirectWatchSettings.readingImportBlocked
        phonePaused = diagnostics.isPhonePaused()
        hasLogs = FileManager.default.fileExists(atPath: DirectWatchSettings.receivedLogURL.path)
        // Existing exports predate receipt tracking. Their file date provides a useful
        // initial value, while every new receipt gets an explicit persisted timestamp.
        lastLogsReceivedAt = UserDefaults.standard.object(forKey: DirectWatchSettings.logsReceivedDateKey) as? Date
            ?? (try? FileManager.default.attributesOfItem(atPath: DirectWatchSettings.receivedLogURL.path)[.modificationDate] as? Date)
        waitingForLogs = UserDefaults.standard.object(forKey: DirectWatchSettings.logsRequestedDateKey) is Date
        logsFailed = UserDefaults.standard.bool(forKey: DirectWatchSettings.logsFailedKey)
        if let status = UserDefaults.standard.string(forKey: DirectWatchSettings.lastStatusKey),
           let date = UserDefaults.standard.object(forKey: DirectWatchSettings.lastStatusDateKey) as? Date {
            // The pending delimiter is a wire-format field. Only its visible heading is localized.
            watchStatus = status
                .replacingOccurrences(of: " (up to 5 minutes)", with: "")
                .replacingOccurrences(of: "; pending=", with: "\n\(TextsDirectWatch.pending): ")
            watchStatusDate = date
        }
    }
}

private struct DirectWatchConnectionToolsForm: View {
    let watchStatus: String
    let watchStatusDate: Date?
    let phoneCollectionDisabled: Binding<Bool>
    let canChangePhoneCollection: Bool
    let phoneCollectionAdvice: String
    let checkingPhoneRelease: Bool
    let readingSyncBlocked: Binding<Bool>
    let canChangeSync: Bool
    let syncAdvice: String
    let logs: DirectWatchLogsStatus
    let requestLogs: () -> Void
    @ScaledMetric(relativeTo: .body) private var logActionIconSize: CGFloat = 18

    var body: some View {
        Form {
            Section {
                Text(watchStatus)
            } header: {
                Text(TextsDirectWatch.watchStatus)
            } footer: {
                if let watchStatusDate {
                    Text(String(format: TextsDirectWatch.receivedFormat, watchStatusDate.formatted(date: .abbreviated, time: .shortened)))
                }
            }
            Section {
                Toggle(TextsDirectWatch.pausePhone, isOn: phoneCollectionDisabled)
                    .disabled(!canChangePhoneCollection)
            } header: {
                Text(TextsDirectWatch.testingDiagnosis)
            } footer: {
                if checkingPhoneRelease {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(phoneCollectionAdvice)
                    }
                } else {
                    Text(phoneCollectionAdvice)
                }
            }
            Section {
                Toggle(TextsDirectWatch.blockPhoneSync, isOn: readingSyncBlocked)
                    .disabled(!canChangeSync)
            } footer: {
                Text(syncAdvice)
            }
            Section(TextsDirectWatch.logs) {
                Button(action: requestLogs) {
                    logActionLabel(TextsDirectWatch.getLogs,
                        symbol: logs.failed ? "exclamationmark.circle" : "arrow.down.circle",
                        iconColor: logs.failed ? .red : ConstantsAppColors.navigationTint)
                }
                .disabled(!logs.canRequest)
                .accessibilityHint(Text(logs.failed ? TextsDirectWatch.logsFailed : ""))
                HStack {
                    Text(TextsDirectWatch.lastLogsReceived)
                        .foregroundStyle(ConstantsAppColors.rowTitleText)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        if logs.waiting { ProgressView().controlSize(.small) }
                        Text(logs.receivedAt?.toStringInUserLocale(timeStyle: .short, dateStyle: .short) ?? "-")
                            .foregroundStyle(logs.highlightReceipt ? Color.green : ConstantsAppColors.rowDetailText)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let shareURL = logs.shareURL {
                    ShareLink(item: shareURL) {
                        logActionLabel(TextsDirectWatch.shareLogs, symbol: "square.and.arrow.up")
                    }
                }
            }
            .tint(ConstantsAppColors.navigationTint)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .colorScheme(.dark)
        .navigationTitle(TextsDirectWatch.testingLogs)
    }

    // ShareLink's automatic Label style gives its symbol a different size and text inset.
    // Both actions use one scalable icon box and spacing.
    private func logActionLabel(_ title: String, symbol: String, iconColor: Color = ConstantsAppColors.navigationTint) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .resizable()
                .scaledToFit()
                .frame(width: logActionIconSize, height: logActionIconSize)
                .foregroundStyle(iconColor)
            Text(title)
        }
        .font(.body)
    }
}
