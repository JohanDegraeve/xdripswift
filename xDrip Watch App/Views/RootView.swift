//
//  RootView.swift
//  xDrip Watch App
//
//  Created by Paul Plant on 21/7/24.
//  Copyright © 2024 Johan Degraeve. All rights reserved.
//

import SwiftUI
import Combine

struct RootView: View {
    var onCollectedReadings: () -> Void = {}
    var onAlerts: () -> Void = {}
    @EnvironmentObject var watchState: WatchStateModel
    @Environment(\.scenePhase) private var scenePhase

    // save the last selected tab on the Watch so re-opening the app returns to the same page
    @AppStorage("watchAppSelectedPage") private var selectedPage = WatchAppPage.main.rawValue

    // keep both main pages on the same chart range so swiping between them only changes whether
    // the AGP background is visible. The chart content should not jump between pages.
    @State private var hoursToShowIndex = ConstantsAppleWatch.hoursToShowDefaultIndex
    @State private var chartEndDate = Date()
    @State private var lastWatchStateRequest = Date.distantPast
    private let phoneLinkProbeTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    
    var body: some View {
        TabView(selection: $selectedPage) {
            // normal main page
            MainView(hoursToShowIndex: $hoursToShowIndex, chartRangeEndDate: $chartEndDate)
                .modifier(DirectWatchCollectionGesture())
                .tag(WatchAppPage.main.rawValue)

            // same main page layout, but with the AGP background enabled in the chart
            MainView(showsAGPBackground: true, hoursToShowIndex: $hoursToShowIndex, chartRangeEndDate: $chartEndDate)
                .modifier(DirectWatchCollectionGesture())
                .tag(WatchAppPage.agp.rawValue)

            // large number page
            BigNumberView()
                .modifier(DirectWatchCollectionGesture())
                .tag(WatchAppPage.bigNumber.rawValue)

            if watchState.watchCollectionViewAvailable {
                DirectWatchCollectionView(collector: watchState.directWatchCollector, onCollectedReadings: onCollectedReadings, onAlerts: onAlerts)
                    .tag(WatchAppPage.directWatch.rawValue)
            }
        }
        .modifier(RootViewTabViewStyleModifier())
        .environmentObject(watchState)
        .onReceive(watchState.timer) { date in
            guard scenePhase == .active else { return }
            // Advance both charts together without redrawing them on every timer tick.
            if date.timeIntervalSince(chartEndDate) >= 30 { chartEndDate = date }
            guard watchState.updatedDate.timeIntervalSince(date) < -5,
                  date.timeIntervalSince(lastWatchStateRequest) >= 10 else { return }
            refreshWatchState(at: date)
        }
        .onChange(of: watchState.bgReadingDate()) { _, readingDate in
            if let readingDate, readingDate > chartEndDate { chartEndDate = readingDate }
        }
        .onChange(of: selectedPage, initial: true) { _, page in
            if page == WatchAppPage.agp.rawValue && scenePhase == .active { requestAGP() }
        }
        .onChange(of: watchState.watchCollectionViewAvailable) { _, available in
            if !available && selectedPage == WatchAppPage.directWatch.rawValue {
                selectedPage = WatchAppPage.main.rawValue
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                let now = Date()
                chartEndDate = max(now, watchState.bgReadingDate() ?? now)
                refreshWatchState(at: now)
                if selectedPage == WatchAppPage.agp.rawValue { requestAGP() }
                watchState.directWatchCollector.foreground()
                if watchState.watchCollectionConfigured && !watchState.directWatchCollector.isPaused {
                    watchState.beginForegroundPhoneLinkCheck()
                    watchState.probePhoneLink()
                }
            }
            else { watchState.directWatchCollector.background() }
        }
        .onReceive(phoneLinkProbeTimer) { _ in
            if scenePhase == .active && watchState.watchCollectionConfigured && !watchState.directWatchCollector.isPaused { watchState.probePhoneLink() }
        }
        .onAppear {
            if scenePhase == .active {
                refreshWatchState(at: Date())
                watchState.directWatchCollector.foreground()
                if watchState.watchCollectionConfigured && !watchState.directWatchCollector.isPaused {
                    watchState.beginForegroundPhoneLinkCheck()
                    watchState.probePhoneLink()
                }
            }
            // if a saved tab value from an older build is invalid, fall back to the normal main page
            if WatchAppPage(rawValue: selectedPage) == nil
                || (!watchState.watchCollectionViewAvailable && selectedPage == WatchAppPage.directWatch.rawValue) {
                selectedPage = WatchAppPage.main.rawValue
            }
        }
    }

    private func refreshWatchState(at date: Date) {
        lastWatchStateRequest = date
        watchState.requestWatchStateUpdate()
    }

    private func requestAGP() {
        let start = chartEndDate.addingTimeInterval(-ConstantsAppleWatch.hoursToShow[hoursToShowIndex] * 3600)
        let end = chartEndDate.addingTimeInterval(MainView.chartTrailingAGPExtension)
        watchState.requestAGPBackground(startDate: start, endDate: end)
    }
}

private enum WatchAppPage: Int {
    case main = 0
    case agp = 1
    case bigNumber = 2
    case directWatch = 3
}

#if os(watchOS)
struct RootViewTabViewStyleModifier: ViewModifier {
    
    func body(content: Content) -> some View {
        content.tabViewStyle(.carousel)
    }
}
#else
struct RootViewTabViewStyleModifier: ViewModifier {
    
    func body(content: Content) -> some View {
        content.tabViewStyle(.page)
    }
}
#endif

#Preview {
    RootView()
}
