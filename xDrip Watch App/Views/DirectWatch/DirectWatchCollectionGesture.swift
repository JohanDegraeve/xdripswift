//
//  DirectWatchCollectionGesture.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 13/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI
import WatchKit

/// Add triple tap alongside the glucose views' existing double-tap and chart gestures.
struct DirectWatchCollectionGesture: ViewModifier {
    @EnvironmentObject private var watchState: WatchStateModel
    @State private var showsHandoffFailure = false
    @State private var handoffFailure = ""
    @State private var handoffDirection: DirectWatchPolicyControls.Direction?

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture(count: 3).onEnded {
                Task { @MainActor in await toggleCollection() }
            })
            .overlay {
                if let handoffDirection {
                    let isReturning = handoffDirection == .toPhone
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: isReturning ? ConstantsDirectWatch.watchSymbol : "iphone")
                                .font(.system(size: 26))
                                .frame(width: 28, height: 28)
                            ProgressView()
                                .progressViewStyle(.circular)
                                .controlSize(.small)
                                .frame(width: 24, height: 24)
                                .clipped()
                            Image(systemName: isReturning ? "iphone" : ConstantsDirectWatch.watchSymbol)
                                .font(.system(size: 26))
                                .frame(width: 28, height: 28)
                        }
                        .accessibilityHidden(true)
                        Text(isReturning ? TextsDirectWatch.returningToPhone : TextsDirectWatch.handoffPending)
                            .font(.body)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                    .background(Color(white: 0.15).opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 12)
                    .allowsHitTesting(false)
                }
            }
            .alert(TextsDirectWatch.title, isPresented: $showsHandoffFailure) {
            } message: {
                Text(handoffFailure)
            }
    }

    @MainActor private func toggleCollection() async {
        guard watchState.watchCollectionViewAvailable else { return }

        let collector = watchState.directWatchCollector
        let status = watchState.singleLinkHandoffStatus
        if status.showsSingleLinkControls {
            guard !watchState.handoffInFlight else { return }
            if status.needsRecovery {
                handoffFailure = TextsDirectWatch.handoffNeedsRecovery
            } else if let request = status.handoffRequest {
                if watchState.canRequestSingleLinkHandoff {
                    // Acknowledge the gesture while the two devices confirm the handoff.
                    handoffDirection = request.direction
                    WKInterfaceDevice.current().play(.click)
                    defer { handoffDirection = nil }
                    do {
                        try await watchState.requestSingleLinkHandoff(request)
                        return
                    } catch DirectWatchSingleLinkPolicy.HandoffError.blocked(_) {
                        handoffFailure = TextsDirectWatch.handoffRequiresNativeAlgorithm
                    } catch {
                        handoffFailure = TextsDirectWatch.handoffUnconfirmed
                    }
                } else {
                    handoffFailure = TextsDirectWatch.openPhoneForHandoff
                }
            } else {
                return
            }
            showsHandoffFailure = true
        } else if collector.hasConfiguredRadio {
            collector.setPaused(!collector.isPaused)
        }
    }
}

/// One overlay above the navigation stack covers every collection-control entry point.
struct DirectWatchCollectionFeedback: ViewModifier {
    @ObservedObject var collector: DirectWatchCollector
    @Environment(\.scenePhase) private var scenePhase
    @State private var feedback: DirectWatchCollector.CollectionFeedback?
    @State private var feedbackID = UUID()
    @State private var feedbackScale: CGFloat = 0.7
    @State private var feedbackOpacity: Double = 0

    func body(content: Content) -> some View {
        content
            .overlay { feedbackOverlay }
            .onChange(of: collector.collectionFeedback?.id) { _, _ in
                // Background commands may provide a haptic, but must not queue a pulse
                // to replay when the user next opens the app.
                guard scenePhase == .active, let latestFeedback = collector.collectionFeedback else { return }
                feedback = latestFeedback
                feedbackScale = 0.7
                feedbackOpacity = 0
                feedbackID = UUID()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    feedback = nil
                    feedbackOpacity = 0
                    feedbackID = UUID()
                }
            }
    }

    private var feedbackOverlay: some View {
        GeometryReader { available in
            let diameter = min(available.size.width, available.size.height) * 0.75
            ZStack {
                Color.black.opacity(0.45)
                if let feedback {
                    let symbolSize = feedback.drawsOuterRing ? diameter * 0.55 : diameter
                    Image(systemName: feedback.symbol)
                        .resizable()
                        .scaledToFit()
                        .frame(width: symbolSize, height: symbolSize)
                        .frame(width: diameter, height: diameter)
                        .background(Color.black.opacity(0.8), in: Circle())
                        .overlay {
                            if feedback.drawsOuterRing {
                                Circle().strokeBorder(lineWidth: diameter * 0.06)
                            }
                        }
                        .foregroundStyle(.colorPrimary)
                        .scaleEffect(feedbackScale)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(feedbackOpacity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(feedback == nil)
        .accessibilityLabel(feedback?.accessibilityLabel ?? "")
        .task(id: feedbackID) { await pulseFeedback() }
    }

    private func pulseFeedback() async {
        guard feedback != nil else { return }
        // Show a one-second pulse. A new action cancels the previous dismissal.
        do {
            withAnimation(.easeOut(duration: 0.3)) {
                feedbackScale = 1
                feedbackOpacity = 1
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            withAnimation(.easeIn(duration: 0.5)) {
                feedbackOpacity = 0
                feedbackScale = 1.15
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            feedback = nil
        } catch { }
    }

}
