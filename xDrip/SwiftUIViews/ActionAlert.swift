//
//  ActionAlert.swift
//  xdrip
//
//  Created by Paul Plant on 9/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// A modal alert for actions that use the app's blue buttons, regardless of the screen tint.
struct ActionAlert<Actions: View>: ViewModifier {
    let title: String?
    var message: String? = nil
    let dismiss: () -> Void
    @ViewBuilder let actions: () -> Actions

    @AccessibilityFocusState private var titleFocused: Bool

    func body(content: Content) -> some View {
        content
            .disabled(title != nil)
            .accessibilityHidden(title != nil)
            .overlay {
                if let title {
                    ZStack {
                        Color.black.opacity(0.45)
                            .ignoresSafeArea()
                            .accessibilityHidden(true)
                        ViewThatFits(in: .vertical) {
                            panel(title: title)
                            ScrollView { panel(title: title) }
                        }
                        .frame(maxWidth: 340)
                        .padding(24)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape, dismiss)
                        .onAppear { titleFocused = true }
                    }
                }
            }
    }

    private func panel(title: String) -> some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            if let message {
                Text(message)
                    .font(.subheadline)
            }
            VStack(spacing: 8, content: actions)
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
    }
}

struct ActionAlertButton: View {
    let title: String
    var role: ButtonRole? = nil
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(red: 0.03, green: 0.34, blue: 0.74))
    }
}
