//
//  LibreCredentialsView.swift
//  xdrip
//
//  Created by Paul Plant on 11/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

struct LibreCredentialsView: View {
    let family: LibreCredentialFamily
    @AppStorage private var fallbackURL: String
    @State private var versions: [Libre3IdentityVersion] = []
    @State private var selected = ""
    @State private var gen2Ready = false
    @State private var busy = false
    @State private var message: String?
    @State private var downloadResult = ""
    @State private var showsDownloadResult = false

    init(family: LibreCredentialFamily) {
        self.family = family
        _fallbackURL = AppStorage(wrappedValue: "", family.fallbackURLKey)
    }

    var body: some View {
        if family == .libre3 {
            credentialsForm.onlineHelp(.libre3Credentials)
        } else {
            credentialsForm
        }
    }

    private var credentialsForm: some View {
        Form {
            Section {
                if family == .libre3 ? versions.isEmpty : !gen2Ready {
                    Label(family == .libre3 ? TextsLibre3.localized("No Libre 3 credentials downloaded")
                          : String(localized: "No Libre 2 Gen 2 credentials downloaded"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Label(TextsLibre3.localized("Downloaded and ready for pairing"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    if family == .libre3 {
                        versionPicker
                    }
                }
            } header: {
                Text(TextsLibre3.localized("Pairing credentials"))
            } footer: {
                Text(family == .libre3
                     ? TextsLibre3.localized("Credentials are downloaded automatically during sensor setup. Change the selected version here only when testing or troubleshooting.")
                     : String(localized: "Credentials are downloaded automatically during sensor setup. They are then available offline."))
            }
            Section {
                TextField(String(localized: "Fallback Download URL"), text: $fallbackURL)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text(String(localized: "Enter a backup HTTPS URL to try if the built-in download sources are unavailable."))
            }
            Section {
                Button(action: downloadCredentials) {
                    Label(TextsLibre3.localized("Download Latest Credentials"), systemImage: "arrow.down.circle")
                }
                if busy { ProgressView() }
                if let message { Text(message).foregroundStyle(.secondary) }
            } footer: {
                if family == .libre3 {
                    Text(TextsLibre3.localized(
                        "Downloads are validated and stored on this device. Previous versions are kept. Changing this selection affects the next NFC pairing. It does not change a connected sensor. To change an active sensor's version, select it here and scan again using the original Receiver ID. Saved sensor connections work offline."
                    ))
                }
            }
        }
        .disabled(busy)
        .navigationTitle(family.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .alert(family.title, isPresented: $showsDownloadResult) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            Text(downloadResult)
        }
    }

    private var versionPicker: some View {
        Picker(Texts_SettingsView.version, selection: $selected) {
            ForEach(versions) { version in
                Text(version.downloadedAt.formatted(date: .abbreviated, time: .omitted))
                    .tag(version.id)
            }
        }
        .pickerStyle(.navigationLink)
        .onChange(of: selected) { value in
            guard !value.isEmpty else { return }
            Task {
                do { try await Libre3IdentityStore.shared.select(value) } catch {
                    message = error.localizedDescription
                    await reload()
                }
            }
        }
    }

    private func downloadCredentials() {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                _ = try LibreCredentialDownload.fallbackURL(fallbackURL)
                let alreadyDownloaded: Bool
                switch family {
                case .libre3:
                    let previousVersions = try await Libre3IdentityStore.shared.versions()
                    let downloaded = try await Libre3IdentityStore.shared.downloadCurrent()
                    alreadyDownloaded = previousVersions.contains(downloaded)
                case .libre2Gen2:
                    alreadyDownloaded = try await Libre2Gen2CredentialStore.shared.cached() != nil
                    _ = try await Libre2Gen2CredentialStore.shared.ensureAvailable(for: .settings)
                }
                await reload()
                downloadResult = TextsLibre3.localized(
                    alreadyDownloaded ? "No new credentials available" : "New credentials downloaded")
                showsDownloadResult = true
            } catch {
                if family == .libre2Gen2, case LibreCredentialDownload.DownloadError.invalidURL = error {
                    Libre2Gen2CredentialStore.log("Settings invalid fallback URL", failed: true)
                }
                message = error.localizedDescription
            }
        }
    }

    @MainActor private func reload() async {
        do {
            switch family {
            case .libre3:
                versions = try await Libre3IdentityStore.shared.versions()
                selected = try await Libre3IdentityStore.shared.selectedVersion() ?? ""
            case .libre2Gen2:
                gen2Ready = try await Libre2Gen2CredentialStore.shared.cached() != nil
            }
        } catch { message = error.localizedDescription }
    }
}
