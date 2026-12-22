//
//  DirectWatchCollectedReadingsView.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 14/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// Show the full local reading history, including readings already synced to the phone.
struct DirectWatchCollectedReadingsView: View {
    @EnvironmentObject private var watchState: WatchStateModel
    @ObservedObject var collector: DirectWatchCollector
    @ObservedObject private var uploadCoordinator: DirectWatchUploadCoordinator
    @ScaledMetric(relativeTo: .body) private var uploadSymbolSize: CGFloat = 14

    init(collector: DirectWatchCollector) {
        self.collector = collector
        uploadCoordinator = collector.uploadCoordinator
    }

    // Use the requested 24-hour HH:mm clock in the device's current time zone.
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        // Show the full local store, including older readings still waiting for phone sync.
        let readings = collector.readingsWithinSessions.sorted { $0.timeStamp > $1.timeStamp }
        let referenced = Set(readings.compactMap(\.collectionSessionId))
        let oldestCollectedAt = readings.compactMap(\.watchCollectedAt).min() ?? .distantPast
        let sessions = collector.collectionSessions.filter {
            referenced.contains($0.id) || $0.startedAt >= oldestCollectedAt
        }.reversed()
        let ungroupedReadings = readings.filter { $0.collectionSessionId == nil }
        List {
            ForEach(Array(sessions)) { session in
                let sessionReadings = readings.filter { $0.collectionSessionId == session.id }
                let showsStart = session.firstReadingID.map { firstID in
                    sessionReadings.contains { $0.id == firstID }
                } ?? true
                // Each collection session has one card, with simple rows inside it.
                Section {
                    VStack(spacing: 6) {
                        // Keep the whole session newest first, including its boundary events.
                        if session.endedAt != nil {
                            sessionBoundary(session, ending: true)
                                .padding(.top, 8)
                        }
                        readingRows(sessionReadings, session: session, showsStart: showsStart)
                        if sessionReadings.isEmpty {
                            Text(TextsDirectWatch.noCollectedReadings)
                                .foregroundStyle(.secondary)
                        }
                        // Hide the start event when the session's earliest readings have expired from the local store.
                        if showsStart {
                            sessionBoundary(session, ending: false)
                                .padding(.bottom, 8)
                        }
                    }
                    .padding(.top, session.id == sessions.first?.id ? 12 : 0)
                }
            }
            // Older app versions did not save sessions. Keep those readings separate
            // without inventing start or stop events for them.
            if !ungroupedReadings.isEmpty {
                Section {
                    VStack(spacing: 6) {
                        readingRows(ungroupedReadings, session: nil)
                    }
                    .padding(.top, sessions.isEmpty ? 12 : 0)
                }
            }
            if readings.isEmpty && sessions.isEmpty {
                Section {
                    Text(TextsDirectWatch.noCollectedReadings)
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                }
            }
        }
        .navigationTitle(TextsDirectWatch.collectedReadings)
    }

    private func readingRows(_ readings: [DirectWatchBgReading], session: DirectWatchCollectionSession?, showsStart: Bool = false) -> some View {
        ForEach(readings) { reading in
            let isBackfilled = reading.isBackfilledInCollectedReadings
            // The interval measures the gap to the earlier reading or session start.
            let hasEarlierReading = reading.id != readings.last?.id
            let interval = !isBackfilled && (showsStart || hasEarlierReading) ? session?.intervalBefore(reading, in: readings) : nil
            let uploadRows = uploadCoordinator.readingUploadRows(for: reading)
            VStack(spacing: 2) {
                ScaledDataSourceRow(height: 24) {
                    HStack(spacing: 4) {
                        Text(Self.timestampFormatter.string(from: reading.timeStamp))
                            .monospacedDigit()
                        if isBackfilled {
                            Circle()
                                .foregroundStyle(ConstantsUI.backfilledReadingIndicatorDotColor)
                                .frame(width: ConstantsUI.backfilledReadingIndicatorDotSize, height: ConstantsUI.backfilledReadingIndicatorDotSize)
                                .accessibilityLabel(Texts_Common.backfilled)
                        }
                    }
                    .accessibilityElement(children: .combine)
                } trailing: {
                    Text(collectedGlucoseText(reading))
                        .monospacedDigit()
                }
                .font(.system(size: 17))
                .foregroundStyle(.colorPrimary)

                if interval != nil || !uploadRows.isEmpty {
                    HStack(spacing: 5) {
                        if let interval {
                            let status = DirectWatchReadingStatus(age: interval)
                            Text(TextsDirectWatch.readingGap(interval))
                                .font(.system(size: 15))
                                .foregroundStyle(ConstantsDirectWatch.statusColor(for: status))
                        }
                        Spacer(minLength: 4)
                        ForEach(uploadRows) { row in uploadStatusIcon(row) }
                    }
                }
            }
            if hasEarlierReading {
                Divider()
            }
        }
    }

    private func collectedGlucoseText(_ reading: DirectWatchBgReading) -> String {
        let value = reading.effectiveGlucoseInMgDl
        if reading.watchAdjustment?.adjustedValue != nil {
            if value >= ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValue { return Texts_Common.HIGH }
            if value <= ConstantsCalibrationAlgorithms.minimumBgReadingCalculatedValue { return Texts_Common.LOW }
        }
        return "\(value.mgDlToMmolAndToString(mgDl: watchState.isMgDl)) \(watchState.bgUnitString())"
    }

    private func uploadStatusIcon(_ row: DirectWatchUploadCoordinator.ReadingUploadRow) -> some View {
        Image(systemName: "icloud.and.arrow.up")
            .font(.system(size: uploadSymbolSize))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(row.status.color)
            .accessibilityLabel(Text(row.title))
            .accessibilityValue(Text(row.status.title))
    }

    private func sessionBoundary(_ session: DirectWatchCollectionSession, ending: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ending ? ConstantsDirectWatch.pauseSymbol : ConstantsDirectWatch.resumeSymbol)
            Text(TextsDirectWatch.sessionBoundary(session, ending: ending))
        }
        .font(.system(size: 15))
        .foregroundStyle(.yellow)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

private extension DirectWatchServiceReadingStatus {
    var color: Color {
        switch self {
        case .uploaded: return .green
        case .pending: return .orange
        case .error: return .red
        case .disabled, .notTracked: return .gray.opacity(0.5)
        }
    }

    var title: String {
        switch self {
        case .uploaded: return TextsDirectWatch.uploaded
        case .pending: return TextsDirectWatch.uploadPending
        case .error: return TextsDirectWatch.uploadError
        case .disabled: return TextsDirectWatch.disabled
        case .notTracked: return TextsDirectWatch.uploadNotTracked
        }
    }
}
