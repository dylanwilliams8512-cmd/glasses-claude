import GlassesCore
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section("Glasses") {
                    LabeledContent("Status", value: statusText)
                    LabeledContent("Glasses nearby", value: model.link.hasDevice ? "yes" : "no")
                    if !model.link.deviceNotice.isEmpty {
                        Text(model.link.deviceNotice)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if !model.link.notice.isEmpty {
                        Text(model.link.notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if model.link.status == .ready || model.link.status == .paused {
                        LabeledContent("Touchpad", value: touchpadText)
                    }
                    if !model.link.lastInput.isEmpty {
                        LabeledContent("Last input", value: model.link.lastInput)
                    }
                    switch model.link.status {
                    case _ where !model.link.isRegistered:
                        Button("Connect to Meta AI") { Task { await model.link.register() } }
                    case .notRegistered, .registered, .stopped, .failed:
                        Button("Start session") { Task { await model.link.connect() } }
                    case .connecting:
                        HStack {
                            ProgressView()
                            Spacer()
                            Button("Cancel", role: .cancel) { model.link.disconnect() }
                        }
                    case .ready, .paused:
                        Button("End session", role: .destructive) { model.link.disconnect() }
                    }
                }

                Section("Ask") {
                    Picker("Mode", selection: $model.settings.mode) {
                        ForEach(AskModeChoice.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if model.settings.mode != .voice {
                        TextField("Question", text: $model.silentQuestion)
                    }
                    Button(model.stage == .idle ? "Ask (or double-tap the glasses)" : model.stage.rawValue.capitalized) {
                        model.ask()
                    }
                    .disabled(model.stage != .idle || model.link.status != .ready)
                }

                Section("Answer") {
                    Text(model.board.text.isEmpty ? "Nothing yet." : model.board.text)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Glasses Claude")
            .toolbar {
                Button("Settings") { showSettings = true }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(settings: model.settings)
            }
        }
    }

    private var touchpadText: String {
        // Paused, a single tap resumes the session; a double tap can't ask.
        if model.link.status == .paused { return "Paused (tap once to resume)" }
        switch model.link.touchpad {
        case .off: return "Off"
        case .starting: return "Starting"
        case .listening: return "Listening (double-tap to ask)"
        case .notListening(let why): return "Not listening: \(why). Use the Ask button."
        }
    }

    private var statusText: String {
        switch model.link.status {
        case .notRegistered: return "Not connected to Meta AI"
        case .registered: return "Registered"
        case .connecting: return "Connecting"
        case .ready: return "Ready"
        case .paused: return "Paused on the glasses (tap the touchpad once to resume)"
        case .stopped: return "Session ended"
        case .failed(let why): return why
        }
    }
}

struct SettingsView: View {
    @Bindable var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section(footer: Text("The relay PC's Tailscale HTTPS address, e.g. https://dorm-pc.tail1234.ts.net (from tailscale serve).")) {
                    TextField("Relay address", text: $settings.relayURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section(footer: Text("Printed by `node relay.mjs --new-token`. Stored in the iPhone Keychain.")) {
                    SecureField("Relay token", text: $settings.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
