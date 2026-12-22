//
//  DirectWatchAlertsView.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 16/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// Watch-local choices stay available without the phone. The phone supplies the daily
/// thresholds, while the Watch evaluates the current local time and communication window.
struct DirectWatchAlertsView: View {
    @ObservedObject var collector: DirectWatchCollector

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            let alerts = collector.alertSettings
            let isMgDl = alerts?.isMgDl ?? true
            List {
                Section {
                    Toggle(isOn: Binding(get: { collector.urgentLowNotificationsEnabled },
                                         set: { collector.setUrgentLowNotificationsEnabled($0) })) {
                        alertLabel(TextsDirectWatch.urgentLow, schedule: alerts?.urgentLowSchedule, isMgDl: isMgDl, at: timeline.date)
                    }
                    Toggle(isOn: Binding(get: { collector.lowNotificationsEnabled },
                                         set: { collector.setLowNotificationsEnabled($0) })) {
                        alertLabel(TextsDirectWatch.low, schedule: alerts?.lowSchedule, isMgDl: isMgDl, at: timeline.date)
                    }
                    Toggle(TextsDirectWatch.missedReadings, isOn: Binding(
                        get: { collector.missedReadingNotificationsEnabled },
                        set: { collector.setMissedReadingNotificationsEnabled($0) }
                    ))
                } footer: {
                    Text(TextsDirectWatch.missedReadingsExplanation + "\n\n" + TextsDirectWatch.alertExplanation)
                        .font(.footnote)
                        .foregroundStyle(.colorSecondary)
                }
            }
            .font(.system(size: 16))
            .foregroundStyle(.colorPrimary)
        }
        .navigationTitle(TextsDirectWatch.alerts)
    }

    private func alertLabel(_ title: String, schedule: [DirectWatchAlertEntry]?, isMgDl: Bool, at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(threshold(schedule, isMgDl: isMgDl, at: date))
                .font(.footnote)
                .foregroundStyle(.colorSecondary)
        }
    }

    private func threshold(_ schedule: [DirectWatchAlertEntry]?, isMgDl: Bool, at date: Date) -> String {
        guard let entry = DirectWatchAlertEntry.current(in: schedule, at: date) else { return TextsDirectWatch.scheduleUnavailable }
        return isMgDl
            ? String(format: "< %.0f mg/dL", entry.threshold)
            : String(format: "< %.1f mmol/L", entry.threshold / 18)
    }
}
