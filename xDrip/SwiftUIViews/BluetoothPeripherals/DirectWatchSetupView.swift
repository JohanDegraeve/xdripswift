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

    struct SavedSetup {
        let optionID: Int
        let binding: DirectWatchConnectionIdentity
        let sensorStartDate: Date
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
    let readSavedSetup: () -> SavedSetup?
    let savedOption: (SavedSetup?) -> Option?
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

struct DirectWatchSingleLinkSetupView: View {
    struct LiveControls {
        let uploadServices: Set<DirectWatchUploadService>
        let connectionReport: @MainActor () -> DirectWatchMessages.SingleLinkStatus?
        let isPhoneCollectionDisabled: @MainActor () -> Bool
        let syncOverride: @MainActor () -> Bool?
        let setSyncBlocked: @MainActor (Bool) -> Void
        let testing: WatchManager.WatchTesting
    }

    typealias Status = (policy: DirectWatchSingleLinkPolicy.PhoneStatus, canExchange: Bool,
                        handoffDirection: DirectWatchPolicyControls.Direction, canHandoff: Bool)
    let readStatus: @MainActor () -> Status
    let updateStandby: @MainActor (DirectWatchSingleLinkPolicy.StandbyAction) async throws -> Void
    let handoff: (@MainActor (DirectWatchPolicyControls.Direction) async throws -> Void)?
    let liveControls: LiveControls
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(DirectWatchUploadSettings.enabledKey) private var cloudUploadEnabled = false
    @State private var displayedStatus: Status?
    @State private var connectionReport: DirectWatchMessages.SingleLinkStatus?
    @State private var statusNow = Date()
    @State private var standbyAction: DirectWatchSingleLinkPolicy.StandbyAction?
    @State private var waitingForHandoff = false
    @State private var failedStandbyAction: DirectWatchSingleLinkPolicy.StandbyAction?

    var body: some View {
        let (status, canExchange, handoffDirection, canHandoff) = displayedStatus ?? readStatus()
        Form {
            let report = status.phase == .collecting ? connectionReport : nil
            let banner = DirectWatchLinkStateBanner(
                title: status.phase.bannerTitle,
                connection: report?.connection, reportedAt: report?.reportedAt, now: statusNow
            )
            Section {
                banner
                    .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                    .listRowBackground(banner.rowBackgroundColor)
            } footer: {
                if let phase = status.phase.bannerPhase { Text(phase) }
                if let report, report.connection.state != .disconnected || banner.isStale {
                    Text(String(format: TextsDirectWatch.lastReportedFormat, report.reportedAt.formatted(
                        date: Calendar.current.isDate(report.reportedAt, inSameDayAs: statusNow) ? .omitted : .numeric, time: .standard
                    )))
                }
                if banner.isStale { Text(TextsDirectWatch.connectionReportStale) }
            }
            if status.isPrepared, let handoff {
                Section {
                    let isReturn = handoffDirection == .toPhone
                    let availability = isReturn
                        ? DirectWatchPolicyControls.HandoffAvailability(isRetry: false, enabled: canHandoff)
                        : status.handoff
                    let returnTitle = status.phase == .returnConfirmationPending
                        ? TextsDirectWatch.retryReturnConfirmation : TextsDirectWatch.returnToPhone
                    DirectWatchHandoffButton(
                        availability: availability, waiting: $waitingForHandoff,
                        title: isReturn ? returnTitle : nil,
                        failureMessage: isReturn ? TextsDirectWatch.returnUnconfirmed : TextsDirectWatch.handoffUnconfirmed
                    ) {
                        try await handoff(handoffDirection)
                    }
                    .id(isReturn)
                    .disabled(!canHandoff || standbyAction != nil)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            } else if !status.isPrepared {
                DirectWatchSetupIntro()
                Section {
                    DirectWatchAddConnectionButton(waiting: standbyAction == .prepare) { changeStandby(.prepare) }
                    .disabled(!canExchange || !status.canPrepare || standbyAction != nil || waitingForHandoff)
                } footer: {
                    if failedStandbyAction == .prepare { Text(TextsDirectWatch.standbyUnconfirmed) }
                    else if !canExchange { Text(TextsDirectWatch.openForStatus) }
                }
            }
            if status.isPrepared {
                DirectWatchUploadReadingsSection(
                    enabled: Binding(get: { cloudUploadEnabled }, set: { DirectWatchUploadReadingsSection.setEnabled($0) }),
                    rows: { WatchManager.directWatchUploadRows(for: liveControls.uploadServices, isPaused: false, isAvailable: liveControls.syncOverride() != nil) }
                )
            }
            Section {
                NavigationLink(TextsDirectWatch.testingLogs) {
                    DirectWatchToolsView(
                        diagnostics: nil, availableActions: { _ in liveControls.syncOverride() == nil ? [] : [.setSyncOverride] },
                        isPhoneCollectionDisabled: liveControls.isPhoneCollectionDisabled,
                        syncOverride: Binding(get: { liveControls.syncOverride() ?? false }, set: { liveControls.setSyncBlocked($0) }),
                        statusFallback: { readStatus().policy.phase.title },
                        testing: liveControls.testing, showsDiscoveryConnectTimeout: true
                    )
                }
            }
            if status.isPrepared {
                Section {
                    Button(standbyAction == .remove ? TextsDirectWatch.connecting : TextsDirectWatch.removeConnection, role: .destructive) {
                        changeStandby(.remove)
                    }
                    .disabled(!canExchange || !status.canRemove || standbyAction != nil || waitingForHandoff)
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
        let status = readStatus()
        displayedStatus = status
        connectionReport = status.policy.phase == .collecting ? liveControls.connectionReport() : nil
        statusNow = .now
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
        case .collecting: TextsDirectWatch.checking
        case .returned: TextsDirectWatch.standby
        default: title
        }
    }

    var bannerPhase: String? {
        switch self {
        case .noConnection: TextsDirectWatch.collectionInactive
        case .standby: TextsDirectWatch.phoneOwnsCollection
        case .collecting: TextsDirectWatch.collectingOnWatch
        case .returned: title
        default: nil
        }
    }

    var title: String {
        switch self {
        case .noConnection: TextsDirectWatch.noConnection
        case .preparingStandby: TextsDirectWatch.preparingStandby
        case .standby: TextsDirectWatch.standby
        case .handoffPending: TextsDirectWatch.handoffPending
        case .collecting: TextsDirectWatch.watchHandoffAccepted
        case .returning: TextsDirectWatch.returningToPhone
        case .returnConfirmationPending: TextsDirectWatch.returnConfirmationPending
        case .returned: TextsDirectWatch.returnedToPhone
        case .revoking: TextsDirectWatch.watchRevocationPending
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
        let testing: WatchManager.WatchTesting?
    }

    let context: DirectWatchSetupContext
    let diagnostics: Diagnostics
    @State private var selectedOption: Int?
    @State private var savedSetup: DirectWatchSetupContext.SavedSetup?
    @State private var pendingConfirmation: DirectWatchSetupContext.Confirmation?
    @State private var showPairingGuidance = false
    @State private var unavailableReason: String?
    @State private var statusNow = Date()
    @State private var watchPaused = false
    @State private var cloudUploadEnabled = false
    @State private var showActivationAdvice = false
    @State private var lastConnectedAt: Date?
    @State private var lastCollectedAt: Date?

    private var savedOption: DirectWatchSetupContext.Option? { context.savedOption(savedSetup) }
    private var enabled: Bool { savedOption != nil }
    private var canAdd: Bool {
        guard let selectedOption else { return false }
        return context.canAdd(option: selectedOption, activeSensorStart: UserDefaults.standard.activeSensorStartDate)
    }
    private func phoneActions(watchCollectionActive: Bool) -> DirectWatchPolicyControls.ActionAvailability {
        let matchingSetup = enabled
        return DirectWatchPolicyControls.phoneActions(
            matchingSetup: matchingSetup, canAdd: !matchingSetup && canAdd, suspended: unavailableReason != nil,
            paused: watchPaused, watchCollectionActive: watchCollectionActive
        )
    }

    var body: some View {
        let availability = phoneActions(watchCollectionActive: false)
        Form {
            Section {
                statusBanner
                    .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                    .listRowBackground(statusBanner.rowBackgroundColor)
            }

            if availability.actions.contains(availability.paused ? .resume : .pause) {
                Section {
                    DirectWatchCollectionControlButton(isPaused: availability.paused) {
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
                    .disabled(!availability.actions.contains(.bind))
                } footer: {
                    if let reason = context.addUnavailableReason(activeSensorStart: UserDefaults.standard.activeSensorStartDate) {
                        Text(reason)
                    }
                }
            }

            if enabled {
                DirectWatchUploadReadingsSection(
                    enabled: Binding(get: { cloudUploadEnabled }, set: {
                        DirectWatchUploadReadingsSection.setEnabled($0)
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
                    DirectWatchToolsView(diagnostics: diagnostics, availableActions: {
                        phoneActions(watchCollectionActive: $0).actions
                    }, testing: diagnostics.testing)
                }
            }

            if availability.actions.contains(.unbind) {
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
            date >= (savedSetup?.sensorStartDate ?? .distantFuture) ? date : nil
        }
        return DirectWatchStatusBanner(isConfigured: enabled, isSuspended: unavailableReason != nil, isPaused: watchPaused,
                                       latestReadingAt: reading, lastConnectedAt: lastConnectedAt,
                                       resumedAt: DirectWatchSettings.collectionControl?.resumedAt(for: savedSetup?.binding),
                                       pausedAt: watchPaused ? DirectWatchSettings.collectionControl?.changedAt : nil, now: statusNow)
    }

    private func reload() {
        DirectWatchCompatibility.migrateSettings()
        statusNow = Date()
        lastConnectedAt = UserDefaults.standard.object(forKey: DirectWatchSettings.lastConnectedDateKey) as? Date
        lastCollectedAt = UserDefaults.standard.object(forKey: DirectWatchSettings.lastCollectedDateKey) as? Date
        unavailableReason = UserDefaults.standard.string(forKey: DirectWatchSettings.unavailableReasonKey)
        savedSetup = context.readSavedSetup()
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

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: DirectWatchUploadSettings.enabledKey)
        if enabled { UserDefaults.standard.set(Date(), forKey: DirectWatchUploadSettings.enabledSinceKey) }
        NotificationCenter.default.post(name: DirectWatchUploadSettings.changed, object: nil)
    }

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

private struct DirectWatchToolsView: View {
    let diagnostics: DirectWatchDualLinkSetupView.Diagnostics?
    let availableActions: @MainActor (Bool) -> Set<DirectWatchPolicyControls.AvailableAction>
    var isPhoneCollectionDisabled: @MainActor () -> Bool = { false }
    var syncOverride = Binding(get: { DirectWatchSettings.readingImportBlocked }, set: DirectWatchSettings.blockReadingImport)
    var statusFallback: @MainActor () -> String = { TextsDirectWatch.openForStatus }
    let testing: WatchManager.WatchTesting?
    var showsDiscoveryConnectTimeout = false
    @State private var watchStatus: String?
    @State private var watchStatusDate: Date?
    @State private var phonePaused = false
    @State private var readingSyncBlocked = false
    @State private var testingSnapshot: WatchManager.WatchTesting.Snapshot?
    @State private var testingNow = Date()
    @State private var updatingLocation = false
    @State private var locationUnconfirmed = false
    @State private var updatingDiscoveryConnectTimeout = false
    @State private var discoveryConnectTimeoutReadAttempt: WatchManager.WatchTesting.Target?
    @State private var hasLogs = false
    @State private var lastLogsReceivedAt: Date?
    @State private var waitingForLogs = false
    @State private var logsFailed = false
    @State private var requestThrottled = false
    @State private var highlightedReceipt: Date?
    @ScaledMetric(relativeTo: .body) private var logActionIconSize: CGFloat = 18

    var body: some View {
        let actions = availableActions(diagnostics?.isWatchCollectionActive() ?? false)
        let status = watchStatus ?? statusFallback()
        let shareURL = hasLogs ? DirectWatchSettings.receivedLogURL : nil
        Form {
            Section {
                Text(status)
            } header: {
                Text(TextsDirectWatch.watchStatus)
            } footer: {
                if let watchStatusDate {
                    Text(String(format: TextsDirectWatch.receivedFormat, watchStatusDate.formatted(date: .abbreviated, time: .shortened)))
                }
            }
            Section {
                Toggle(TextsDirectWatch.pausePhone, isOn: Binding(get: { phonePaused }, set: {
                    diagnostics?.setPhonePaused($0)
                    reload()
                }))
                .disabled(!actions.contains(.setPhoneOverride))
            } header: {
                Text(TextsDirectWatch.testingDiagnosis)
            } footer: {
                Text(TextsDirectWatch.phoneCollectionAdvice)
            }
            Section {
                Toggle(TextsDirectWatch.blockPhoneSync, isOn: Binding(get: { readingSyncBlocked }, set: {
                    syncOverride.wrappedValue = $0
                    reload()
                }))
                .disabled(!actions.contains(.setSyncOverride))
            } footer: {
                Text(TextsDirectWatch.blockPhoneSyncAdvice)
            }
            watchLocationSection(testingSnapshot)
            watchBLEProbeSection(testingSnapshot)
            if showsDiscoveryConnectTimeout { discoveryConnectTimeoutSection }
            Section(TextsDirectWatch.logs) {
                Button {
                    requestThrottled = true
                    waitingForLogs = true
                    logsFailed = false
                    NotificationCenter.default.post(name: DirectWatchSettings.requestLogs, object: nil)
                } label: {
                    logActionLabel(TextsDirectWatch.getLogs,
                        symbol: logsFailed ? "exclamationmark.circle" : "arrow.down.circle",
                        iconColor: logsFailed ? .red : ConstantsAppColors.navigationTint)
                }
                .disabled(requestThrottled)
                .accessibilityHint(Text(logsFailed ? TextsDirectWatch.logsFailed : ""))
                HStack {
                    Text(TextsDirectWatch.lastLogsReceived)
                        .foregroundStyle(ConstantsAppColors.rowTitleText)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        if waitingForLogs { ProgressView().controlSize(.small) }
                        Text(lastLogsReceivedAt?.toStringInUserLocale(timeStyle: .short, dateStyle: .short) ?? "-")
                            .foregroundStyle(highlightedReceipt != nil ? Color.green : ConstantsAppColors.rowDetailText)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let shareURL {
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
        .task(id: discoveryConnectTimeoutReadTarget) {
            guard let target = discoveryConnectTimeoutReadTarget, discoveryConnectTimeoutReadAttempt != target else { return }
            await updateDiscoveryConnectTimeout(.readDiscoveryConnectTimeout, target: target)
        }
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

    private var discoveryConnectTimeoutReadTarget: WatchManager.WatchTesting.Target? {
        guard showsDiscoveryConnectTimeout, let snapshot = testingSnapshot,
              snapshot.canSend, snapshot.discoveryConnectTimeout == nil else { return nil }
        return snapshot.target
    }

    private var discoveryConnectTimeoutSection: some View {
        Section {
            if let snapshot = testingSnapshot {
                if let timeout = snapshot.discoveryConnectTimeout {
                    Picker(TextsDirectWatch.discoveryConnectTimeout, selection: Binding(get: { timeout }, set: { value in
                        guard value != timeout else { return }
                        Task { await updateDiscoveryConnectTimeout(.setDiscoveryConnectTimeout(value), target: snapshot.target) }
                    })) {
                        ForEach(DirectWatchTestRequest.DiscoveryConnectTimeout.allCases, id: \.self) {
                            Text(TextsDirectWatch.discoveryConnectTimeoutSeconds($0.rawValue)).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                } else {
                    Button(TextsDirectWatch.checkDiscoveryConnectTimeout) {
                        Task { await updateDiscoveryConnectTimeout(.readDiscoveryConnectTimeout, target: snapshot.target) }
                    }
                }
            } else {
                Text(TextsDirectWatch.watchTestWaitingForCollection)
            }
        } header: {
            Text(TextsDirectWatch.discoveryConnectTimeout)
        } footer: {
            Text(TextsDirectWatch.discoveryConnectTimeoutAdvice)
        }
        .disabled(updatingDiscoveryConnectTimeout || updatingLocation || testingSnapshot?.canSend != true)
    }

    @MainActor private func updateDiscoveryConnectTimeout(
        _ action: DirectWatchTestRequest.Action, target: WatchManager.WatchTesting.Target
    ) async {
        guard let testing, !updatingDiscoveryConnectTimeout, !updatingLocation else { return }
        if case .readDiscoveryConnectTimeout = action { discoveryConnectTimeoutReadAttempt = target }
        else { discoveryConnectTimeoutReadAttempt = nil }
        updatingDiscoveryConnectTimeout = true
        _ = await testing.run(action, target)
        updatingDiscoveryConnectTimeout = false
        reload()
    }

    @ViewBuilder private func watchBLEProbeSection(_ snapshot: WatchManager.WatchTesting.Snapshot?) -> some View {
        let status = snapshot?.bleProbe ?? .off
        Section {
            Toggle(TextsDirectWatch.watchBLEProbe, isOn: Binding(get: { status.isOn }, set: { enabled in
                guard let snapshot, let testing else { return }
                testing.setBLEProbe(enabled, snapshot.target)
                reload()
            }))
            .disabled(!status.isOn && (updatingLocation || updatingDiscoveryConnectTimeout || snapshot?.canSend != true))
        } footer: {
            switch status {
            case .arming: Text("Setting up the probe on your Watch.")
            case .waiting: Text(TextsDirectWatch.watchBLEProbeWaiting)
            case .received(let receipt): Text(TextsDirectWatch.watchBLEProbeReceived(at: receipt))
            case .openWatch: Text(TextsDirectWatch.watchTestOpenWatch)
            case .unavailable: Text("Couldn’t confirm probe setup on your Watch.")
            case .off:
                Text(snapshot == nil ? TextsDirectWatch.watchTestWaitingForCollection : TextsDirectWatch.watchBLEProbeAdvice)
            }
        }
    }

    @ViewBuilder private func watchLocationSection(_ snapshot: WatchManager.WatchTesting.Snapshot?) -> some View {
        let report = snapshot?.location
        let location = report?.status.settings ?? DirectWatchTestLocation()
        let isFresh = report?.isFresh(at: testingNow) == true
        let busy = updatingLocation || updatingDiscoveryConnectTimeout || snapshot?.canSend != true
        Section {
            Toggle(TextsDirectWatch.watchLocation, isOn: Binding(get: { location.enabled }, set: {
                setWatchLocation(.init(enabled: $0, accuracy: location.accuracy), target: snapshot?.target)
            }))
            if location.enabled {
                if isFresh && report?.status.approximate == true {
                    LabeledContent(TextsDirectWatch.watchLocationAccuracy, value: TextsDirectWatch.approximateLocation)
                } else {
                    Picker(TextsDirectWatch.watchLocationAccuracy, selection: Binding(get: { location.accuracy }, set: {
                        setWatchLocation(.init(enabled: true, accuracy: $0), target: snapshot?.target)
                    })) {
                        ForEach(DirectWatchTestLocation.Accuracy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
            }
        } header: {
            Text(TextsDirectWatch.watchBackgroundCollection)
        } footer: {
            Text(locationFooter(isFresh ? report : nil))
            if snapshot == nil { Text(TextsDirectWatch.watchTestWaitingForCollection) }
            if !isFresh, let report {
                Text("\(TextsDirectWatch.lastReported) \(TextsDirectWatch.connectionClock(report.observedAt, at: testingNow))")
            }
        }
        .disabled(busy)
    }

    private func locationFooter(_ report: DirectWatchTestLocation.Report?) -> String {
        if updatingLocation { return TextsDirectWatch.watchLocationUpdating }
        if locationUnconfirmed { return TextsDirectWatch.watchLocationUnconfirmed }
        switch report?.status.phase {
        case .waitingForCollection: return TextsDirectWatch.watchTestWaitingForCollection
        case .openWatch: return TextsDirectWatch.watchTestOpenWatch
        case .permissionRequired: return TextsDirectWatch.watchLocationPermission
        case .permissionDenied: return TextsDirectWatch.watchLocationDenied
        case .starting: return TextsDirectWatch.watchLocationStarting
        case .receiving: return TextsDirectWatch.watchLocationReceived(at: report?.lastUpdateReceivedAt)
        case .unavailable: return TextsDirectWatch.watchLocationUnavailable
        case .off, nil: return TextsDirectWatch.watchLocationAdvice
        }
    }

    private func setWatchLocation(_ settings: DirectWatchTestLocation, target: WatchManager.WatchTesting.Target?) {
        guard let testing, let target, !updatingLocation else { return }
        updatingLocation = true
        Task { @MainActor in
            let result = await testing.run(.setLocation(settings), target)
            reload()
            updatingLocation = false
            guard testingSnapshot?.target == target else { return }
            locationUnconfirmed = result != .locationUpdated
        }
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

    private func reload() {
        readingSyncBlocked = syncOverride.wrappedValue
        testingNow = .now
        let snapshot = testing?.snapshot()
        if snapshot?.target != testingSnapshot?.target {
            locationUnconfirmed = false
            discoveryConnectTimeoutReadAttempt = nil
        }
        testingSnapshot = snapshot
        phonePaused = diagnostics?.isPhonePaused() ?? isPhoneCollectionDisabled()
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
