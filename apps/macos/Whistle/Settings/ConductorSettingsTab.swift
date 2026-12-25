// ConductorSettingsTab.swift
// Settings -> Conductor: the local connection and the saved chats.

import SwiftUI
import WhistleCore

struct ConductorSettingsTab: View {
    @ObservedObject var conductor: ConductorController

    @State private var address = ""
    @State private var chatLink = ""

    var body: some View {
        Form {
            connectionSection
            chatsSection
        }
        .formStyle(.grouped)
        .padding(12)
        .onAppear { address = conductor.serverAddress }
        .onChange(of: conductor.serverAddress) { _, new in address = new }
    }

    private var connectionSection: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(statusColor)
                Text(statusText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                connectionButtons
            }

            HStack {
                TextField("Address:", text: $address, prompt: Text("http://127.0.0.1:…"))
                    .onSubmit { save() }
                Button("Save") { save() }
                    .disabled(address == conductor.serverAddress)
            }

            if let error = conductor.lastErrorMessage {
                Text(error).foregroundStyle(.red).font(.callout)
            }
        } header: {
            Text("Connection")
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(ConductorHelp.setupSteps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). ") + Text(LocalizedStringKey(step))
                }
                Text("The address can change if Conductor's port was taken; copy it again if Whistle can't reach it.")
                Button("Open Conductor") { ConductorHelp.openConductor() }
                    .buttonStyle(.link)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var connectionButtons: some View {
        switch conductor.state {
        case .notConfigured, .disconnected:
            Button("Connect") { connect() }
        case .connecting:
            ProgressView().controlSize(.small)
            Button("Cancel") { conductor.cancelConnect() }
        case .connected:
            Button("Disconnect") { Task { await conductor.disconnect() } }
        case .reauthRequired, .unreachable:
            Button("Reconnect") { connect() }
        }
    }

    private var chatsSection: some View {
        Section("Conductors") {
            ForEach(conductor.targets) { target in
                HStack {
                    Button {
                        conductor.setDefaultTarget(id: target.id)
                    } label: {
                        Image(systemName: target.id == conductor.defaultTargetId ? "largecircle.fill.circle" : "circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Send here by default")
                    ConductorNameField(target: target, conductor: conductor)
                    Button("Remove", role: .destructive) { conductor.removeTarget(id: target.id) }
                        .buttonStyle(.borderless)
                }
            }

            HStack {
                TextField("Add Conductor:", text: $chatLink, prompt: Text("Paste a chat link"))
                    .onSubmit { add() }
                if conductor.isAddingTarget {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Add") { add() }
                }
            }
            .disabled(conductor.state != .connected)

            Text(conductor.state == .connected ? ConductorHelp.chatLinkHint : "Connect to add a Conductor.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        switch conductor.state {
        case .notConfigured: return "Not set up"
        case .disconnected: return "Not connected"
        case .connecting: return "Finish signing in in your browser…"
        case .connected: return "Connected"
        case .reauthRequired: return "Sign-in expired — reconnect"
        case let .unreachable(message): return message
        }
    }

    private var statusColor: Color {
        switch conductor.state {
        case .connected: return .green
        case .reauthRequired, .unreachable: return .orange
        case .notConfigured, .disconnected, .connecting: return .secondary
        }
    }

    private func save() {
        Task { await conductor.setServerAddress(address) }
    }

    private func connect() {
        Task {
            if address != conductor.serverAddress, !address.isEmpty {
                guard await conductor.setServerAddress(address) else { return }
            }
            await conductor.connect()
        }
    }

    private func add() {
        Task {
            if await conductor.addTarget(fromLink: chatLink) { chatLink = "" }
        }
    }
}

/// Inline rename, committed on Return.
private struct ConductorNameField: View {
    let target: ConductorTarget
    let conductor: ConductorController

    @State private var name = ""

    var body: some View {
        TextField("Name", text: $name)
            .labelsHidden()
            .textFieldStyle(.plain)
            .onSubmit { conductor.renameTarget(id: target.id, name: name) }
            .onAppear { name = target.name }
    }
}
