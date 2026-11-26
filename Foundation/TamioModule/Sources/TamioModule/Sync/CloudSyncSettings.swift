//
//  CloudSyncSettings.swift
//  TamioModule
//
//  The rows of Settings › General › Cloud Sync, shared between macOS and iOS.
//

import SwiftUI
import TamioDesign
#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif

public struct CloudSyncSettings: View {
    private enum ConnectionFeedback: Equatable {
        case saved
        case success(String)
        case failure(String)
    }

    @ObservedObject private var sync = CloudSync.shared
    @State private var asking: PassphraseSheet.Purpose?
    @State private var confirmsDelete = false
    /// The passphrase, while the user has it showing.
    @State private var shown: String?
    @State private var r2Draft = R2SyncConfig()
    @State private var isCheckingRemote = false
    @State private var isTestingConnection = false
    @State private var connectionFeedback: ConnectionFeedback?
    @State private var toggleError: String?

    public init() {}

    public var body: some View {
        RXDividedStack {
            RXFormRow("Sync Service", description: "\(backendDescription)") {
                RXSegmented(
                    selection: Binding(
                        get: { sync.backend },
                        set: { newBackend in
                            shown = nil
                            toggleError = nil
                            connectionFeedback = nil
                            sync.selectBackend(newBackend)
                        }
                    ),
                    options: [
                        RXSegmented.Option(SyncBackend.iCloud, "iCloud"),
                        RXSegmented.Option(SyncBackend.cloudflareR2, "Cloudflare R2"),
                    ],
                    caps: false
                )
            }

            if sync.backend == .cloudflareR2 {
                r2ConfigurationSection
            }

            RXFormRow(syncToggleTitle, description: "\(syncDescription)") {
                HStack(spacing: RX.Space.s2) {
                    if isCheckingRemote {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Toggle(syncToggleTitle, isOn: Binding(
                        get: { sync.isOn },
                        set: { on in
                            if on {
                                beginEnableSync()
                            } else {
                                toggleError = nil
                                sync.turnOff()
                            }
                        }
                    ))
                    .labelsHidden()
                    .rxSwitchToggle()
                    .tint(.rxAccent)
                    #if os(macOS) || targetEnvironment(macCatalyst)
                        .controlSize(.small)
                    #endif
                        .disabled(toggleDisabled)
                }
            }

            if sync.isOn {
                RXFormRow("Status", description: "\(statusText)") {
                    HStack(spacing: RX.Space.s2) {
                        switch sync.status {
                        case .locked:
                            Button("Enter Passphrase…") { asking = .enter }
                                .buttonStyle(.rx(size: .small))
                            Button("Replace…") { asking = .change }
                                .buttonStyle(.rx(size: .small))
                        case .unreadable:
                            Button("Replace…") { asking = .change }
                                .buttonStyle(.rx(size: .small))
                        case .unavailable, .off:
                            EmptyView()
                        case .syncing, .synced, .failed:
                            Button("Sync Now") { sync.sync() }
                                .buttonStyle(.rx(size: .small))
                                .disabled(sync.status == .syncing)
                        }
                    }
                }
                SwitchRow("Servers", description: "Addresses, names, groups and comments.", isOn: $sync.syncsServers)
                SwitchRow(
                    "Identities",
                    description: "User names, passwords and private keys.",
                    isOn: $sync.syncsIdentities
                )
                SwitchRow("Snippets", description: "Saved commands and their groups.", isOn: $sync.syncsSnippets)
                SwitchRow("Port forwards", description: "Local and remote forwards, and the server each uses.", isOn: $sync.syncsPortForwards)
                SwitchRow(
                    "Known hosts",
                    description: "The servers' keys: one trusted on a device is trusted on the others.",
                    isOn: $sync.syncsKnownHosts
                )
                SwitchRow(
                    "Settings",
                    description: "Appearance, the terminal's configuration, sessions, hidden files, the connection timeout and live status.",
                    isOn: $sync.syncsSettings
                )
                SwitchRow(
                    "Agent activity",
                    description: "What agents did on each server, so agents on other devices know.",
                    isOn: $sync.syncsActivity
                )
                RXFormRow("Passphrase", description: "\(passphraseDescription)") {
                    HStack(spacing: RX.Space.s2) {
                        if let passphrase = sync.currentPassphrase {
                            Button(shown == nil ? String(localized: "Show") : String(localized: "Hide")) {
                                shown = shown == nil ? passphrase : nil
                            }
                            .buttonStyle(.rx(size: .small))
                            if shown != nil {
                                Button("Copy") { copyToPasteboard(passphrase) }
                                    .buttonStyle(.rx(size: .small))
                            }
                        }
                        Button("Change…") { asking = .change }
                            .buttonStyle(.rx(size: .small))
                    }
                }
                RXFormRow(deleteRowTitle, description: "Remove it and stop syncing on this device.") {
                    Button("Delete…") { confirmsDelete = true }
                        .buttonStyle(.rx(size: .small))
                }
            }
        }
        .onAppear {
            r2Draft = sync.r2Config
        }
        .onChange(of: sync.r2Config) { _, newValue in
            if r2Draft != newValue {
                r2Draft = newValue
            }
        }
        .sheet(item: $asking) { purpose in
            PassphraseSheet(purpose: purpose, backend: sync.backend) { passphrase in
                switch purpose {
                case .create, .enter: sync.turnOn(passphrase: passphrase)
                case .change: sync.replaceStoredData(passphrase: passphrase)
                }
            }
        }
        .alert(deleteAlertTitle, isPresented: $confirmsDelete) {
            Button("Delete", role: .destructive) { sync.deleteStoredData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
            Your servers and identities stay on this device. A device that still syncs will store \
            its own again, so turn sync off there too.
            """)
        }
    }

    private var r2ConfigurationSection: some View {
        VStack(alignment: .leading, spacing: RX.Space.s3) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Cloudflare R2")
                    .font(.rxBody)
                    .foregroundStyle(.rxInk)
                HelpText("S3 API endpoint, bucket, and R2 API token credentials. Encrypted locally before upload.")
            }

            r2Field("Endpoint", help: "Account ID or https://<account_id>.r2.cloudflarestorage.com") {
                TextField("https://<account_id>.r2.cloudflarestorage.com", text: $r2Draft.endpoint)
                    .textFieldStyle(.rxMono)
                    .autocorrectionDisabled(true)
                    #if canImport(UIKit)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    #endif
            }

            r2Field("Bucket") {
                TextField("tamio-sync", text: $r2Draft.bucket)
                    .textFieldStyle(.rxMono)
                    .autocorrectionDisabled(true)
                    #if canImport(UIKit)
                        .textInputAutocapitalization(.never)
                    #endif
            }

            r2Field("Object Key") {
                TextField(R2SyncConfig.defaultObjectKey, text: $r2Draft.objectKey)
                    .textFieldStyle(.rxMono)
                    .autocorrectionDisabled(true)
                    #if canImport(UIKit)
                        .textInputAutocapitalization(.never)
                    #endif
            }

            r2Field("Access Key ID") {
                TextField("", text: $r2Draft.accessKeyID)
                    .textFieldStyle(.rxMono)
                    .autocorrectionDisabled(true)
                    #if canImport(UIKit)
                        .textInputAutocapitalization(.never)
                    #endif
            }

            r2Field("Secret Access Key") {
                SecureField("", text: $r2Draft.secretAccessKey)
                    .textFieldStyle(.rxMono)
                    .autocorrectionDisabled(true)
                    #if canImport(UIKit)
                        .textInputAutocapitalization(.never)
                    #endif
            }

            HStack(spacing: RX.Space.s2) {
                Button("Save") {
                    toggleError = nil
                    sync.saveR2Config(r2Draft)
                    connectionFeedback = .saved
                }
                .buttonStyle(hasUnsavedR2Changes && r2Draft.validationProblem == nil
                    ? .rx(.primary, size: .small)
                    : .rx(size: .small))
                .disabled(!hasUnsavedR2Changes)

                Button("Test Connection") {
                    testR2Connection()
                }
                .buttonStyle(.rx(size: .small))
                .disabled(isTestingConnection)

                if isTestingConnection {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
            }

            if let connectionFeedback {
                feedbackView(connectionFeedback)
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func r2Field<Content: View>(
        _ label: LocalizedStringKey,
        help: LocalizedStringKey? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        RXField(label, help: help) {
            content()
        }
        .onChange(of: r2Draft) { _, _ in
            toggleError = nil
            if case .saved = connectionFeedback {
                connectionFeedback = nil
            }
        }
    }

    @ViewBuilder
    private func feedbackView(_ feedback: ConnectionFeedback) -> some View {
        switch feedback {
        case .saved:
            Text("Configuration saved.")
                .font(.rxHelp)
                .foregroundStyle(.rxInkSecondary)
        case let .success(message):
            Text(verbatim: message)
                .font(.rxHelp)
                .foregroundStyle(.rxSuccess)
                .fixedSize(horizontal: false, vertical: true)
        case let .failure(message):
            Text(verbatim: message)
                .font(.rxHelp)
                .foregroundStyle(.rxDanger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hasUnsavedR2Changes: Bool {
        r2Draft != sync.r2Config
    }

    private var toggleDisabled: Bool {
        if isCheckingRemote { return true }
        if sync.isOn { return false }
        if sync.backend == .cloudflareR2 {
            return !TamioStore.savesChanges || r2Draft.validationProblem != nil
        }
        return sync.problem != nil
    }

    private var backendDescription: String {
        switch sync.backend {
        case .iCloud:
            return String(localized: "Uses Apple iCloud Key-Value Store (requires an iCloud-signed build).")
        case .cloudflareR2:
            return String(localized: "Uses your own Cloudflare R2 bucket without requiring iCloud signing.")
        }
    }

    private var syncToggleTitle: String {
        switch sync.backend {
        case .iCloud: return String(localized: "Sync with iCloud")
        case .cloudflareR2: return String(localized: "Sync with Cloudflare R2")
        }
    }

    private var deleteRowTitle: String {
        switch sync.backend {
        case .iCloud: return String(localized: "Data in iCloud")
        case .cloudflareR2: return String(localized: "Data in Cloudflare R2")
        }
    }

    private var deleteAlertTitle: String {
        switch sync.backend {
        case .iCloud: return String(localized: "Delete what Tamio keeps in iCloud?")
        case .cloudflareR2: return String(localized: "Delete what Tamio keeps in Cloudflare R2?")
        }
    }

    private var passphraseDescription: String {
        if let shown {
            switch sync.backend {
            case .iCloud:
                return String(localized: "\(shown) — type it on a device without iCloud Keychain.")
            case .cloudflareR2:
                return String(localized: "\(shown) — enter it on your other devices.")
            }
        }
        switch sync.backend {
        case .iCloud:
            return String(localized: "Your other devices take it from iCloud Keychain, or ask for it.")
        case .cloudflareR2:
            return String(localized: "Enter this passphrase on your other devices to decrypt synced data.")
        }
    }

    private var syncDescription: String {
        if let toggleError {
            return toggleError
        }
        if !sync.isOn {
            if sync.backend == .cloudflareR2 {
                if !TamioStore.savesChanges, let problem = sync.problem {
                    return problem
                }
                if let draftProblem = r2Draft.validationProblem {
                    return draftProblem
                }
            } else if let problem = sync.problem {
                return problem
            }
        }
        switch sync.backend {
        case .iCloud:
            return String(localized: """
            On unless you turn it off, so your servers and what agents did on them are never lost \
            with a Mac. Everything is encrypted on this device before it goes to iCloud, under a \
            passphrase kept in your iCloud Keychain, so your other Macs sync by themselves. Apple \
            cannot read it.
            """)
        case .cloudflareR2:
            return String(localized: "Everything is encrypted on this device before it is uploaded to your Cloudflare R2 bucket, under a passphrase only your devices know.")
        }
    }

    private var statusText: String {
        switch sync.status {
        case .off: return ""
        case let .unavailable(reason): return reason
        case .syncing: return String(localized: "Syncing…")
        case let .synced(date):
            return String(localized: "Up to date. Last synced at \(date.formatted(date: .omitted, time: .shortened)).")
        case .locked:
            switch sync.backend {
            case .iCloud:
                return String(localized: """
                The passphrase on this device does not open what is in iCloud. Enter the one your \
                other device uses, or replace what is stored with this device's data.
                """)
            case .cloudflareR2:
                return String(localized: """
                The passphrase on this device does not open what is in Cloudflare R2. Enter the one your \
                other device uses, or replace what is stored with this device's data.
                """)
            }
        case .unreadable:
            switch sync.backend {
            case .iCloud:
                return String(localized: "What is in iCloud cannot be read. Replace it with this device's data to go on.")
            case .cloudflareR2:
                return String(localized: "What is in Cloudflare R2 cannot be read. Replace it with this device's data to go on.")
            }
        case let .failed(reason): return reason
        }
    }

    private func beginEnableSync() {
        toggleError = nil
        connectionFeedback = nil
        if sync.backend == .cloudflareR2, r2Draft != sync.r2Config {
            if let problem = r2Draft.validationProblem {
                toggleError = problem
                return
            }
            sync.saveR2Config(r2Draft)
        }
        if let problem = sync.problem {
            toggleError = problem
            return
        }
        guard !isCheckingRemote else { return }
        isCheckingRemote = true
        Task {
            defer { isCheckingRemote = false }
            do {
                let hasData = try await sync.checkHasStoredData()
                asking = hasData ? .enter : .create
            } catch {
                toggleError = error.localizedDescription
            }
        }
    }

    private func testR2Connection() {
        guard !isTestingConnection else { return }
        toggleError = nil
        if let validationProblem = r2Draft.validationProblem {
            connectionFeedback = .failure(validationProblem)
            return
        }
        if r2Draft != sync.r2Config {
            sync.saveR2Config(r2Draft)
        }
        isTestingConnection = true
        connectionFeedback = nil
        Task {
            defer { isTestingConnection = false }
            do {
                switch try await sync.testR2Connection(using: r2Draft) {
                case .connectedEmpty:
                    connectionFeedback = .success(String(localized: "Connected to Cloudflare R2 (bucket ready, no sync data yet)."))
                case .connectedWithData:
                    connectionFeedback = .success(String(localized: "Connected to Cloudflare R2 (existing encrypted sync data found)."))
                }
            } catch {
                connectionFeedback = .failure(error.localizedDescription)
            }
        }
    }

    private func copyToPasteboard(_ value: String) {
        #if canImport(UIKit)
            UIPasteboard.general.string = value
        #elseif canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        #endif
    }
}

private struct PassphraseSheet: View {
    enum Purpose: String, Identifiable {
        /// The first device: choose a passphrase.
        case create
        /// Another device stored data already: give its passphrase.
        case enter
        /// Choose a new passphrase and store this device's data under it.
        case change

        var id: String { rawValue }
    }

    let purpose: Purpose
    let backend: SyncBackend
    let done: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var again = ""
    @FocusState private var focused: Bool

    private var chooses: Bool { purpose != .enter }

    private var problem: String? {
        guard chooses else { return nil }
        if passphrase.isEmpty { return nil }
        if passphrase.count < CloudSync.minimumPassphraseLength {
            return String(localized: "At least \(CloudSync.minimumPassphraseLength) characters.")
        }
        if !again.isEmpty, again != passphrase { return String(localized: "The two do not match.") }
        return nil
    }

    private var ready: Bool {
        if chooses {
            return passphrase.count >= CloudSync.minimumPassphraseLength && again == passphrase
        }
        return !passphrase.isEmpty
    }

    private var title: String {
        switch purpose {
        case .create: return String(localized: "Choose a Passphrase")
        case .enter: return String(localized: "Enter Your Passphrase")
        case .change: return String(localized: "Choose a New Passphrase")
        }
    }

    private var lead: String {
        switch purpose {
        case .create:
            return String(localized: """
            It encrypts your servers and identities before they leave this device. You will \
            enter it once on each of your devices. It cannot be recovered if you forget it.
            """)
        case .enter:
            switch backend {
            case .iCloud:
                return String(localized: "iCloud already holds data from one of your devices. Enter the passphrase you chose there.")
            case .cloudflareR2:
                return String(localized: "Cloudflare R2 already holds data from one of your devices. Enter the passphrase you chose there.")
            }
        case .change:
            switch backend {
            case .iCloud:
                return String(localized: """
                What is in iCloud is replaced with this device's servers and identities, encrypted \
                with the new passphrase. Your other devices will ask for it.
                """)
            case .cloudflareR2:
                return String(localized: """
                What is in Cloudflare R2 is replaced with this device's servers and identities, encrypted \
                with the new passphrase. Your other devices will ask for it.
                """)
            }
        }
    }

    var body: some View {
        SheetScaffold(title, lead: "\(lead)") {
            VStack(alignment: .leading, spacing: RX.Space.s4) {
                RXField("Passphrase", error: chooses ? nil : problem) {
                    SecureField("", text: $passphrase)
                        .textFieldStyle(.rx)
                        .focused($focused)
                        .onSubmit(submit)
                }
                if chooses {
                    RXField("Again", error: problem) {
                        SecureField("", text: $again)
                            .textFieldStyle(.rx)
                            .onSubmit(submit)
                    }
                }
            }
        } footer: {
            Button("Cancel") { dismiss() }
                .buttonStyle(.rx)
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button(purpose == .change ? String(localized: "Replace") : String(localized: "Turn On"), action: submit)
                .buttonStyle(.rxPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready)
        }
        #if targetEnvironment(macCatalyst) || os(macOS)
        .frame(width: 440)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium, .large])
        #endif
        .onAppear { focused = true }
    }

    private func submit() {
        guard ready else { return }
        done(passphrase)
        dismiss()
    }
}
