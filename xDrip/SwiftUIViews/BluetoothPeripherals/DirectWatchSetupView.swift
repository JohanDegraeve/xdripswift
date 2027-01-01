//
//  DirectWatchSetupView.swift
//  xdripswift
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Combine
import SwiftUI

extension View {
    /// SwiftUI holds a lock during the action of `onReceive`, and needs the same lock when a setting changes. The app would hang if the
    /// action waits for the Bluetooth queue while that queue writes a setting.
    func onReceiveOutsideUpdate<P: Publisher>(_ publisher: P, perform action: @escaping () -> Void) -> some View where P.Failure == Never {
        onReceive(publisher.receive(on: DispatchQueue.main)) { _ in DispatchQueue.main.async(execute: action) }
    }
}

enum DirectWatchSensorReadiness {
    case warmingUp
    case waitingForReading

    var title: String {
        switch self {
        case .warmingUp: Texts_Common.sensorWarmingUp
        case .waitingForReading: TextsDirectWatch.waitingForSensorReading
        }
    }
}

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
    let sensorReadiness: @MainActor (Date) -> DirectWatchSensorReadiness?
    let readSavedSetup: () -> SavedSetup?
    let savedOption: (SavedSetup?) -> Option?
    let addConnection: (Int, Date, Bool, Double, Double) -> Bool

    func canAdd(option: Int, activeSensorStart: Date?) -> Bool {
        options.contains { $0.id == option && $0.isAvailable } && unavailableReason == nil && activeSensorStart != nil
    }

    func addUnavailableReason(activeSensorStart: Date?, showsSensorReadiness: Bool) -> String? {
        if let unavailableReason { return unavailableReason }
        if activeSensorStart == nil && !showsSensorReadiness { return missingSensorReason }
        return options.contains(where: \.isAvailable) ? nil : noOptionReason
    }
}

struct DirectWatchSingleLinkSetupView: View {
    struct LiveControls {
        let uploadServices: Set<DirectWatchUploadService>
        let connectionReport: @MainActor () -> DirectWatchMessages.SingleLinkStatus?
        let readingStatus: @MainActor (Date) -> DirectWatchReadingStatus
        let sensorReadiness: @MainActor (Date) -> DirectWatchSensorReadiness?
        let syncOverride: @MainActor () -> Bool?
        let setSyncBlocked: @MainActor (Bool) -> Void
        let cancelQueuedHandoff: @MainActor () -> Void
        /// Only for a Libre 2 sensor.
        var autoHandoff: DirectWatchAutoHandoffPhone?
    }

    typealias Status = DirectWatchSingleLinkPhoneCoordinator.PhoneSetupStatus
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
    @State private var autoHandoff = AutoHandoff()

    private struct AutoHandoff {
        var isAvailable = false
        var isOn = false
        var status: String?
        /// The Dexcom screen with its own button can be gone.
        var canRemoveOtherSetup = false
        var couldNotSave = false
    }

    var body: some View {
        let (status, canExchange, handoffDirection, canHandoff, handoffQueued, queuedHandoffFailure, requiresNativeAlgorithm) = displayedStatus ?? readStatus()
        let readiness = liveControls.sensorReadiness(statusNow)
        Form {
            let report = status.phase == .collecting ? connectionReport : nil
            let banner = DirectWatchLinkStateBanner(
                title: status.phase == .noConnection ? readiness?.title ?? status.phase.bannerTitle : status.phase.bannerTitle,
                connection: report?.connection, reportedAt: report?.reportedAt, now: statusNow
            )
            let readyBanner = DirectWatchReadyBanner()
            let isReady = status.phase == .standby || status.phase == .returned
            Section {
                Group {
                    if isReady { readyBanner } else { banner }
                }
                .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                .listRowBackground(isReady ? readyBanner.rowBackgroundColor : banner.rowBackgroundColor)
            } footer: {
                if status.phase == .noConnection && readiness != nil { Text(TextsDirectWatch.waitForPhoneReading) }
                switch status.phase {
                case .suspended:
                    Text(TextsDirectWatch.waitForPhoneSensor)
                case .standby, .returned, .returnConfirmationPending:
                    DirectWatchCollectorLabel(watchStatus: nil)
                case .collecting:
                    DirectWatchCollectorLabel(watchStatus: liveControls.readingStatus(statusNow))
                default:
                    EmptyView()
                }
                if let report, report.connection.state != .disconnected || banner.isStale {
                    Text(String(format: TextsDirectWatch.lastReportedFormat, report.reportedAt.formatted(
                        date: Calendar.current.isDate(report.reportedAt, inSameDayAs: statusNow) ? .omitted : .numeric, time: .standard
                    )))
                }
                if banner.isStale { Text(TextsDirectWatch.connectionReportStale) }
            }
            if handoffQueued {
                Section {
                    Button(TextsDirectWatch.cancelQueuedSwitch, action: liveControls.cancelQueuedHandoff)
                } footer: {
                    Text(requiresNativeAlgorithm ? TextsDirectWatch.handoffRequiresNativeAlgorithm : TextsDirectWatch.queuedSwitchAdvice)
                }
            } else if status.isPrepared, status.phase != .suspended, let handoff {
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
                } footer: {
                    if status.phase == .standby, let readiness {
                        Text(readiness.title)
                        Text(TextsDirectWatch.waitForPhoneReading)
                    }
                    if requiresNativeAlgorithm {
                        Text(TextsDirectWatch.handoffRequiresNativeAlgorithm)
                    } else if let queuedHandoffFailure {
                        Text(queuedHandoffFailure)
                    } else if canHandoff || waitingForHandoff {
                        Text(TextsDirectWatch.openWatchForHandoff)
                    } else if !status.handoff.isRetry
                                && (status.phase == .standby || status.phase == .returned) {
                        Text(TextsDirectWatch.waitForPhoneSensor)
                    }
                }
            } else if !status.isPrepared {
                Section {
                    DirectWatchAddConnectionButton(
                        waiting: standbyAction == .prepare,
                        title: status.phase == .preparingStandby ? TextsDirectWatch.tryAgain : TextsDirectWatch.addConnection
                    ) { changeStandby(.prepare) }
                    .disabled(!status.canPrepare || standbyAction != nil || waitingForHandoff)
                } footer: {
                    if failedStandbyAction == .prepare { Text(TextsDirectWatch.addConnectionUnconfirmed) }
                    else if !UserDefaults.standard.isMaster { Text(TextsDirectWatch.masterRequired) }
                    else if status.phase == .preparingStandby { Text(TextsDirectWatch.queuedConnectionAdvice) }
                    else if status.canPrepare { Text(TextsDirectWatch.addWatchConnectionAdvice) }
                    else if !canExchange { Text(TextsDirectWatch.checkWatchForStandby) }
                    else if readiness == nil && standbyAction == nil { Text(TextsDirectWatch.waitForPhoneSensor) }
                }
            }
            if autoHandoff.isAvailable {
                Section {
                    Toggle(TextsDirectWatch.autoHandoff, isOn: Binding(get: { autoHandoff.isOn }, set: { isOn in
                        autoHandoff.isOn = isOn
                        // Waits for the Bluetooth queue, so not during the action of a view. See `onReceiveOutsideUpdate`.
                        DispatchQueue.main.async {
                            let saved = liveControls.autoHandoff?.setOn(isOn) == true
                            refreshStatus()
                            autoHandoff.couldNotSave = !saved
                        }
                    }))
                    if autoHandoff.canRemoveOtherSetup {
                        Button(TextsDirectWatch.removeConnection, role: .destructive) {
                            DispatchQueue.main.async {
                                DirectWatchSettings.removeConnection()
                                refreshStatus()
                            }
                        }
                    }
                } footer: {
                    if autoHandoff.couldNotSave { Text(TextsDirectWatch.autoHandoffNotSaved) }
                    else { Text(autoHandoff.status ?? TextsDirectWatch.autoHandoffAdvice) }
                }
            }
            if status.isPrepared || autoHandoff.isOn {
                DirectWatchUploadReadingsSection(
                    enabled: Binding(get: { cloudUploadEnabled }, set: { DirectWatchUploadReadingsSection.setEnabled($0) }),
                    rows: {
                        WatchManager.directWatchUploadRows(
                            for: liveControls.uploadServices,
                            isPaused: !autoHandoff.isOn && (status.phase == .standby || status.phase == .suspended || status.phase == .returned || status.phase == .returnConfirmationPending),
                            isAvailable: autoHandoff.isOn || liveControls.syncOverride() != nil
                        )
                    }
                )
            }
            Section {
                NavigationLink(TextsDirectWatch.testingLogs) {
                    DirectWatchToolsView(
                        diagnostics: nil, availableActions: { _ in liveControls.syncOverride() == nil ? [] : [.setSyncOverride] },
                        syncOverride: Binding(get: { liveControls.syncOverride() ?? false }, set: { liveControls.setSyncBlocked($0) }),
                        singleLinkStatus: {
                            let phase = readStatus().policy.phase
                            let report = phase == .collecting ? liveControls.connectionReport() : nil
                            return (report.map { TextsDirectWatch.singleLinkState($0.connection.state) } ?? phase.title, report?.reportedAt)
                        }
                    )
                }
            }
            if status.isPrepared {
                Section {
                    Button(standbyAction == .remove ? TextsDirectWatch.connecting : TextsDirectWatch.removeConnection, role: .destructive) {
                        changeStandby(.remove)
                    }
                    .disabled(!canExchange || !status.canRemove || handoffQueued || standbyAction != nil || waitingForHandoff)
                } footer: {
                    if failedStandbyAction == .remove { Text(TextsDirectWatch.standbyRemovalUnconfirmed) }
                    else if !canExchange { Text(TextsDirectWatch.openForStatus) }
                }
            }
        }
        .directWatchSetupFormStyle()
        .onAppear { DispatchQueue.main.async(execute: refreshStatus) }
        .onReceiveOutsideUpdate(NotificationCenter.default.publisher(for: DirectWatchSettings.statusChanged), perform: refreshStatus)
        .onReceiveOutsideUpdate(Timer.publish(every: 5, on: .main, in: .common).autoconnect(), perform: refreshStatus)
        .onReceiveOutsideUpdate(UserDefaults.standard.publisher(for: \.activeSensorStartDate), perform: refreshStatus)
        .onReceiveOutsideUpdate(UserDefaults.standard.publisher(for: \.isMaster), perform: refreshStatus)
        .onChange(of: scenePhase) { phase in
            if phase == .active { DispatchQueue.main.async(execute: refreshStatus) }
        }
    }

    private func refreshStatus() {
        let status = readStatus()
        displayedStatus = status
        connectionReport = status.policy.phase == .collecting ? liveControls.connectionReport() : nil
        statusNow = .now
        if let phone = liveControls.autoHandoff {
            autoHandoff = .init(isAvailable: phone.isAvailable, isOn: phone.isOn,
                                 status: phone.status.map(TextsDirectWatch.autoHandoffOnPhone),
                                 canRemoveOtherSetup: phone.status == .otherSetup)
        }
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
        case .noConnection: TextsDirectWatch.noConnection
        case .collecting: TextsDirectWatch.checking
        default: title
        }
    }

    var title: String {
        switch self {
        case .noConnection: TextsDirectWatch.noConnection
        case .preparingStandby: TextsDirectWatch.connectionQueued
        case .standby: TextsDirectWatch.ready
        case .suspended: TextsDirectWatch.suspended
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
    var title = TextsDirectWatch.addConnection
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(waiting ? TextsDirectWatch.connecting : title)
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
        let readiness = enabled ? nil : context.sensorReadiness(statusNow)
        Form {
            if let readiness {
                let banner = DirectWatchLinkStateBanner(title: readiness.title)
                Section {
                    banner
                        .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                        .listRowBackground(banner.rowBackgroundColor)
                } footer: {
                    Text(TextsDirectWatch.waitForPhoneReading)
                }
            } else {
                Section {
                    statusBanner
                        .listRowInsets(ConstantsUI.bluetoothPeripheralStatusBannerRowInsets)
                        .listRowBackground(statusBanner.rowBackgroundColor)
                }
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

            if !enabled && readiness == nil { DirectWatchSetupIntro() }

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
                    if let reason = context.addUnavailableReason(activeSensorStart: UserDefaults.standard.activeSensorStartDate,
                                                                 showsSensorReadiness: readiness != nil) {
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
                    })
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
    var syncOverride = Binding(get: { DirectWatchSettings.readingImportBlocked }, set: DirectWatchSettings.blockReadingImport)
    var singleLinkStatus: (@MainActor () -> (title: String, date: Date?))?
    @State private var watchStatus: String?
    @State private var watchStatusDate: Date?
    @State private var phonePaused = false
    @State private var readingSyncBlocked = false
    @State private var hasLogs = false
    @State private var lastLogsReceivedAt: Date?
    @State private var waitingForLogs = false
    @State private var logsFailed = false
    @State private var requestThrottled = false
    @State private var highlightedReceipt: Date?
    @ScaledMetric(relativeTo: .body) private var logActionIconSize: CGFloat = 18

    var body: some View {
        let actions = availableActions(diagnostics?.isWatchCollectionActive() ?? false)
        let status = watchStatus ?? TextsDirectWatch.openForStatus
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
            if let diagnostics {
                Section {
                    Toggle(TextsDirectWatch.pausePhone, isOn: Binding(get: { phonePaused }, set: {
                        diagnostics.setPhonePaused($0)
                        reload()
                    }))
                    .disabled(!actions.contains(.setPhoneOverride))
                } header: {
                    Text(TextsDirectWatch.testingDiagnosis)
                } footer: {
                    Text(TextsDirectWatch.phoneCollectionAdvice)
                }
            }
            if diagnostics != nil || actions.contains(.setSyncOverride) {
                Section {
                    Toggle(TextsDirectWatch.blockPhoneSync, isOn: Binding(get: { readingSyncBlocked }, set: {
                        syncOverride.wrappedValue = $0
                        reload()
                    }))
                    .disabled(!actions.contains(.setSyncOverride))
                } footer: {
                    Text(TextsDirectWatch.blockPhoneSyncAdvice)
                }
            }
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
        .onReceiveOutsideUpdate(NotificationCenter.default.publisher(for: DirectWatchSettings.changed), perform: reload)
        .onReceiveOutsideUpdate(NotificationCenter.default.publisher(for: DirectWatchSettings.statusChanged), perform: reload)
        .onReceiveOutsideUpdate(NotificationCenter.default.publisher(for: DirectWatchSettings.logsChanged)) {
            let previous = lastLogsReceivedAt
            reload()
            if let receivedAt = lastLogsReceivedAt, receivedAt != previous {
                highlightedReceipt = receivedAt
            }
        }
        .onReceiveOutsideUpdate(Timer.publish(every: 5, on: .main, in: .common).autoconnect(), perform: reload)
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
        phonePaused = diagnostics?.isPhonePaused() ?? false
        hasLogs = FileManager.default.fileExists(atPath: DirectWatchSettings.receivedLogURL.path)
        // Existing exports predate receipt tracking. Their file date provides a useful
        // initial value, while every new receipt gets an explicit persisted timestamp.
        lastLogsReceivedAt = UserDefaults.standard.object(forKey: DirectWatchSettings.logsReceivedDateKey) as? Date
            ?? (try? FileManager.default.attributesOfItem(atPath: DirectWatchSettings.receivedLogURL.path)[.modificationDate] as? Date)
        waitingForLogs = UserDefaults.standard.object(forKey: DirectWatchSettings.logsRequestedDateKey) is Date
        logsFailed = UserDefaults.standard.bool(forKey: DirectWatchSettings.logsFailedKey)
        if let singleLinkStatus {
            let status = singleLinkStatus()
            watchStatus = status.title
            watchStatusDate = status.date
        } else if let status = UserDefaults.standard.string(forKey: DirectWatchSettings.lastStatusKey),
           let date = UserDefaults.standard.object(forKey: DirectWatchSettings.lastStatusDateKey) as? Date {
            // The pending delimiter is a wire-format field. Only its visible heading is localized.
            watchStatus = status
                .replacingOccurrences(of: " (up to 5 minutes)", with: "")
                .replacingOccurrences(of: "; pending=", with: "\n\(TextsDirectWatch.pending): ")
            watchStatusDate = date
        }
    }
}
