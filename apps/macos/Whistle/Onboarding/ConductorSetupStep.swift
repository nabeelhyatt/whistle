// ConductorSetupStep.swift
// The wizard's two Conductor screens: connect to the local Conductor, then
// pick the chat captures go to. `ConductorHelp` is shared with Settings.

import AppKit
import SwiftUI
import WhistleCore

enum ConductorHelp {
    static let setupSteps = [
        "Open Conductor → Settings → Remote control.",
        "Turn on **Allow remote control**.",
        "Turn on **Allow other apps to control Conductor over MCP**.",
        "An address appears under that setting. Copy it and paste it below.",
    ]

    /// Conductor shows the step 3 setting only when its `local-mcp-apps`
    /// feature flag is on for the account (checked in Conductor 0.107.2:
    /// the row renders on the Remote control tab only when that flag is on
    /// and the workspace is local). Users without the flag can't connect
    /// Whistle yet, so say that instead of leaving them searching.
    static let missingSettingHint = "Don't see the setting in step 3? Conductor is still rolling it out, so it may not be on for your account yet, and Whistle can't connect until it is. It isn't on the MCP or Conductors tabs, and \"Remote execution MCP\" under Advanced is a different setting."

    static let chatLinkHint = "In Conductor, copy the link to the chat that should receive captures."

    static func openConductor() {
        let workspace = NSWorkspace.shared
        if let app = workspace.urlForApplication(withBundleIdentifier: "com.conductor.app") {
            workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        } else if let url = URL(string: "conductor://") {
            workspace.open(url)
        }
    }
}

struct ConductorConnectStep: View {
    @ObservedObject var viewModel: OnboardingViewModel
    @ObservedObject var conductor: ConductorController

    private var isConnecting: Bool { conductor.state == .connecting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect Whistle to Conductor")
                .font(.title2.bold())

            ForEach(Array(ConductorHelp.setupSteps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1).").foregroundStyle(.secondary)
                    Text(LocalizedStringKey(step)).fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(ConductorHelp.missingSettingHint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("Open Conductor") { ConductorHelp.openConductor() }

            TextField("Address", text: $viewModel.addressInput, prompt: Text("http://127.0.0.1:…"))
                .textFieldStyle(.roundedBorder)
                .disabled(isConnecting)

            if let error = conductor.lastErrorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            HStack {
                if isConnecting {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { conductor.cancelConnect() }
                } else {
                    if viewModel.isConductorSetupOnly {
                        Button("Not now") { viewModel.skipConductorSetup() }
                    }
                    Spacer()
                    Button("Connect") { Task { await viewModel.connectConductor() } }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
    }
}

struct ConductorPickStep: View {
    @ObservedObject var viewModel: OnboardingViewModel
    @ObservedObject var conductor: ConductorController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Which Conductor should captures go to?")
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
            Text(ConductorHelp.chatLinkHint)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                TextField("Chat link", text: $viewModel.chatLinkInput, prompt: Text("conductor://workspace?…"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit { Task { await viewModel.addConductor() } }
                if conductor.isAddingTarget {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Add") { Task { await viewModel.addConductor() } }
                }
            }

            ForEach(conductor.targets) { target in
                Label(target.name, systemImage: "checkmark.circle")
            }

            if let error = conductor.lastErrorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if conductor.state == .reauthRequired || conductor.state == .disconnected {
                Button("Reconnect") { Task { await conductor.connect() } }
            }

            Spacer()

            HStack {
                Spacer()
                Button("Continue") { viewModel.continueFromPick() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(conductor.targets.isEmpty)
            }
        }
        .padding(24)
    }
}
