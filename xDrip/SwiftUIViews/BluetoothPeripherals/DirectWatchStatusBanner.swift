//
//  DirectWatchStatusBanner.swift
//  xDrip
//
//  Created by Paul Plant on 13/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// Reading freshness determines status. Resume/connection time determines the elapsed counter.
struct DirectWatchStatusBanner: View {
    let isConfigured: Bool
    let isSuspended: Bool
    var isPaused = false
    let latestReadingAt: Date?
    var lastConnectedAt: Date? = nil
    var resumedAt: Date? = nil
    var pausedAt: Date? = nil
    let now: Date

    private var status: DirectWatchReadingStatus {
        DirectWatchReadingStatus(isConfigured: isConfigured, isSuspended: isSuspended,
                                 latestReadingAt: latestReadingAt, now: now, isPaused: isPaused,
                                 resumedAt: resumedAt, lastConnectedAt: lastConnectedAt)
    }

    private var color: Color { ConstantsDirectWatch.statusColor(for: status) }

    var body: some View {
        DirectWatchBannerLayout(title: status.title, symbol: ConstantsDirectWatch.watchSymbol(for: status),
                                color: color, rowBackgroundColor: rowBackgroundColor) {
            counterRow
        }
    }

    @ViewBuilder private var counterRow: some View {
        if isConfigured {
            #if os(watchOS)
            ScaledDataSourceRow(height: 22) {
                if isPaused {
                    Text(TextsDirectWatch.pausedSince(pausedAt))
                        .foregroundStyle(Color("colorSecondary"))
                        .lineLimit(1)
                } else { counterLeadingText }
            } trailing: {
                if !isPaused { counterTrailingText }
            }
            #else
            if isPaused {
                Text(TextsDirectWatch.pausedSince(pausedAt))
                    .foregroundStyle(Color("colorSecondary"))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 5) {
                    counterLeadingText
                    Spacer(minLength: 6)
                    counterTrailingText
                }
                .lineLimit(1)
            }
            #endif
        }
    }

    private var counterLeadingText: some View {
        Text(counterReference.map { date in
            Calendar.current.isDate(date, inSameDayAs: now)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits))
        } ?? "--:--")
        .foregroundStyle(.secondary)
    }

    private var counterTrailingText: some View {
        HStack(spacing: 5) {
            Image(systemName: "clock")
                .accessibilityHidden(true)
            Text(counterText).monospacedDigit()
        }
        .foregroundStyle(counterColor)
    }

    private var counterReference: Date? {
        DirectWatchCollectionPolicy.counterReference(resumedAt: resumedAt, lastConnectedAt: lastConnectedAt)
    }

    private var counterText: String {
        guard let elapsed = DirectWatchCollectionPolicy.counterElapsed(resumedAt: resumedAt, lastConnectedAt: lastConnectedAt,
                                                                        isPaused: isPaused, now: now) else { return "--:--" }
        let seconds = Int(elapsed)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    var rowBackgroundColor: Color {
        #if os(watchOS)
        return color.opacity(0.25)
        #else
        switch status {
        case .current: return ConstantsUI.activeRowBackgroundColor
        case .connecting, .delayed, .suspended: return ConstantsUI.connectingRowBackgroundColor
        case .waiting, .overdue: return Color.red.opacity(0.12)
        case .off, .paused: return Color(.secondarySystemGroupedBackground)
        }
        #endif
    }

    private var counterColor: Color {
        guard !isPaused, let counterReference else { return ConstantsDirectWatch.statusColor(for: .paused) }
        let age = DirectWatchReadingStatus(age: now.timeIntervalSince(counterReference))
        // A fresh resume is orange while waiting. It must still reach the overdue colour
        // if no connection arrives, rather than keeping an arbitrarily old counter orange.
        if age == .current { return status == .connecting ? .orange : .secondary }
        return ConstantsDirectWatch.statusColor(for: age)
    }


}


private struct DirectWatchBannerLayout<Details: View>: View {
    let title: String
    let symbol: String
    let color: Color
    let rowBackgroundColor: Color
    @ViewBuilder let details: () -> Details

    var body: some View {
        #if os(watchOS)
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 16))
                    .foregroundStyle(color)
                Text(title)
                    .fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
            }
            details()
        }
        .font(.system(size: 17))
        .padding(.horizontal, 7)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackgroundColor, in: RoundedRectangle(cornerRadius: 10))
        #else
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Color(.colorPrimary))
                    .fixedSize(horizontal: false, vertical: true)
                details()
                    .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The Form supplies standard 16-point horizontal insets around this content.
        .padding(.vertical, 14)
        #endif
    }
}

/// The same primary action appears on the phone and Watch.
struct DirectWatchCollectionControlButton: View {
    let title: String
    let symbol: String
    var loading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if loading { ProgressView().controlSize(.small).frame(width: 22, height: 22) }
                else { Image(systemName: symbol).font(.system(size: 22)) }
                Text(title)
                    .font(.system(size: 17))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            }
        }
        .buttonStyle(DirectWatchButtonStyle())
    }
}

extension DirectWatchCollectionControlButton {
    init(isPaused: Bool, action: @escaping () -> Void) {
        self.init(title: isPaused ? TextsDirectWatch.resume : TextsDirectWatch.pause,
                  symbol: isPaused ? ConstantsDirectWatch.resumeSymbol : ConstantsDirectWatch.pauseSymbol, action: action)
    }
}

/// The native Bluetooth status row shared by the device detail and Direct to Watch pages.
struct BluetoothConnectionStatusRow: View {
    let title: String
    let antenna: String
    let tint: Color
    let elapsed: Text?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: antenna)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24)

            Text(title)
                .foregroundStyle(Color("colorPrimary"))

            Spacer()

            if let elapsed {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .accessibilityHidden(true)

                    elapsed.monospacedDigit()
                }
                .foregroundStyle(Color("colorSecondary"))
            }
        }
        .padding(.vertical, 3)
    }
}

struct DirectWatchLinkStateBanner: View {
    let title: String
    var connection: DirectWatchSingleLinkConnection? = nil
    var reportedAt: Date? = nil
    var now: Date = .now

    var isStale: Bool { reportedAt.map { now.timeIntervalSince($0) > 2 * 60 } ?? false }

    #if os(watchOS)
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private var statusTitle: String {
        connection.map { TextsDirectWatch.singleLinkState($0.state) } ?? title
    }

    private var rowBackgroundColor: Color {
        switch connection?.state {
        case .connected: ConstantsUI.activeRowBackgroundColor
        case .waiting, .scanning, .reconnecting: ConstantsUI.connectingRowBackgroundColor
        case .disconnected, .unavailable, nil: Color.secondary.opacity(0.15)
        }
    }
    #else
    private var nativeStatus: BluetoothPeripheralDisplayStatus {
        switch connection?.state {
        case .connected: .connected
        case .waiting: .connecting
        case .scanning: .discovering
        case .reconnecting: .reconnecting
        case .disconnected, .unavailable, nil: .notScanning
        }
    }

    var rowBackgroundColor: Color {
        (isStale ? BluetoothPeripheralDisplayStatus.notScanning : nativeStatus).rowBackgroundColor
    }

    private var statusTitle: String {
        guard let connection else { return title }
        return connection.state == .unavailable ? TextsDirectWatch.bluetoothUnavailable : nativeStatus.fullStatusText
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let date = timerOrigin {
                #if os(watchOS)
                titleLabel
                rowWithElapsed(leading: startClock(date), since: date)
                #else
                rowWithElapsed(leading: titleLabel, since: date)
                startClock(date)
                #endif
            } else {
                titleLabel
            }
        }
        #if os(watchOS)
        .padding(.horizontal, 7)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackgroundColor, in: RoundedRectangle(cornerRadius: 10))
        #else
        .padding(.vertical, 3)
        #endif
    }

    private func rowWithElapsed(leading: some View, since date: Date) -> some View {
        let elapsed = elapsedLabel(since: date)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                leading
                Spacer(minLength: 4)
                elapsed
            }
            VStack(alignment: .leading, spacing: 4) {
                leading
                elapsed
            }
        }
    }

    private var titleLabel: some View {
        Text(statusTitle)
            .font(.headline)
            .foregroundStyle(Color("colorPrimary"))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func startClock(_ date: Date) -> some View {
        Text(date, format: .dateTime.hour().minute())
            .foregroundStyle(.secondary)
    }

    private func elapsedLabel(since date: Date) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "clock")
                .accessibilityHidden(true)
            elapsed(since: date).monospacedDigit()
        }
        .foregroundStyle(Color(isStale ? "colorSecondary" : "colorPrimary"))
    }

    private var timerOrigin: Date? {
        guard let connection, connection.state.showsConnectionTimer else { return nil }
        let legacyDate: Date? = switch connection.state {
        case .scanning: connection.scanningObservedAt
        case .connected: connection.lastConnectedAt
        default: nil
        }
        return connection.connectionTimerStartedAt ?? legacyDate
    }

    private func elapsed(since date: Date) -> Text {
        let reference = isStale ? reportedAt ?? now : now
        #if os(watchOS)
        if isLuminanceReduced {
            let seconds = Int(max(0, reference.timeIntervalSince(date)))
            let units: Set<Duration.UnitsFormatStyle.Unit> = switch seconds {
            case 86_400...: [.days, .hours]
            case 3_600...: [.hours, .minutes]
            default: [.minutes]
            }
            let duration = Duration.seconds(max(60, seconds)).formatted(
                .units(allowed: units, width: .condensedAbbreviated, fractionalPart: .hide(rounded: .towardZero))
            )
            return seconds < 60 ? Text("<\(duration)") : Text(verbatim: duration)
        }
        #endif
        if !isStale, date <= now {
            return Text(date, style: .timer)
        }
        let seconds = Int(max(0, reference.timeIntervalSince(date)))
        return Text(verbatim: String(format: "%02d:%02d", seconds / 60, seconds % 60))
    }
}

struct DirectWatchHandoffButton: View {
    let availability: DirectWatchPolicyControls.HandoffAvailability
    @Binding var waiting: Bool
    var title: String? = nil
    var failureMessage = TextsDirectWatch.handoffUnconfirmed
    let handoff: @MainActor () async throws -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DirectWatchCollectionControlButton(
                title: title ?? (availability.isRetry ? TextsDirectWatch.handoffRetry : TextsDirectWatch.handoff),
                symbol: "arrow.left.arrow.right.circle", loading: waiting
            ) {
                waiting = true
                failure = nil
                Task { @MainActor in
                    defer { waiting = false }
                    do { try await handoff() }
                    catch DirectWatchSingleLinkPolicy.HandoffError.blocked(_) { failure = TextsDirectWatch.handoffRequiresNativeAlgorithm }
                    catch { failure = failureMessage }
                }
            }
            .disabled(!availability.enabled || waiting)
            .opacity(isEnabled && (availability.enabled || waiting) ? 1 : 0.6)
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// All collection actions share the same muted blue surface, including disabled actions.
struct DirectWatchButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color("colorPrimary"))
            .padding(.horizontal, 7)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(ConstantsDirectWatch.buttonBackground, in: RoundedRectangle(cornerRadius: 10))
    }
}
