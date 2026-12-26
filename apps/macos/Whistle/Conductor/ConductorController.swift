// ConductorController.swift
// The app's single object for talking to a local Conductor: connection state,
// the saved chats, and sending a capture. Init reads only `UserDefaults`-backed
// settings -- the Keychain and the network are touched on user action only.

import Foundation
import WhistleCore

enum ConductorConnectionState: Equatable {
    case notConfigured
    case disconnected
    case connecting
    case connected
    case reauthRequired
    case unreachable(String)
}

/// Why a send didn't happen, and what the user can do about it.
struct ConductorSendFailure: Error, Equatable {
    enum Action: Equatable {
        case reconnect
        case openSettings
        case retry
    }

    var message: String
    var action: Action

    var actionTitle: String {
        switch action {
        case .reconnect: return "Reconnect"
        case .openSettings: return "Open Settings"
        case .retry: return "Retry"
        }
    }
}

@MainActor
final class ConductorController: ObservableObject {
    @Published private(set) var state: ConductorConnectionState
    @Published private(set) var serverAddress: String
    @Published private(set) var targets: [ConductorTarget]
    @Published private(set) var defaultTargetId: String?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var isAddingTarget = false
    private(set) var discoveryStrategy: ConductorDiscovery.Strategy = .pasteLink

    var defaultTarget: ConductorTarget? {
        targets.first { $0.id == defaultTargetId } ?? targets.first
    }

    private var settings: ConductorSettings {
        didSet {
            settingsStore.save(settings)
            serverAddress = settings.serverURL?.absoluteString ?? ""
            targets = settings.targets
            defaultTargetId = settings.defaultTargetId
        }
    }

    private let settingsStore: any ConductorSettingsStoring
    private let connection: ConductorConnection
    private var connectTask: Task<[String], Error>?
    private var connectWasCancelled = false

    init(
        settingsStore: any ConductorSettingsStoring,
        credentialStore: any ConductorCredentialStore,
        browser: any OAuthBrowserFlow,
        transport: any MCPHTTPTransport = URLSessionMCPTransport(),
        clientVersion: String
    ) {
        self.settingsStore = settingsStore
        connection = ConductorConnection(
            transport: transport,
            browser: browser,
            credentialStore: credentialStore,
            clientVersion: clientVersion
        )
        let settings = settingsStore.load()
        self.settings = settings
        serverAddress = settings.serverURL?.absoluteString ?? ""
        targets = settings.targets
        defaultTargetId = settings.defaultTargetId
        if settings.serverURL == nil {
            state = .notConfigured
        } else {
            state = settings.hasConnected ? .connected : .disconnected
        }
    }

    // MARK: - Address

    /// Validates and saves a pasted address. A new port keeps the sign-in; a
    /// new host or path drops it.
    @discardableResult
    func setServerAddress(_ raw: String) async -> Bool {
        let url: URL
        switch ConductorServerAddress.normalize(raw) {
        case let .success(value):
            url = value
        case let .failure(error):
            lastErrorMessage = Self.message(for: error)
            return false
        }
        lastErrorMessage = nil
        let old = settings.serverURL
        guard url != old else { return true }
        await abortConnect()

        if let old, old.scheme != url.scheme || old.host != url.host || old.path != url.path {
            await clearCredentials()
            settings.hasConnected = false
            state = .disconnected
        }
        settings.serverURL = url
        switch state {
        case .notConfigured, .unreachable: state = .disconnected
        default: break
        }
        return true
    }

    // MARK: - Connect / disconnect

    func connect() async {
        guard connectTask == nil else { return }
        guard let url = settings.serverURL else {
            lastErrorMessage = Self.message(for: .empty)
            return
        }
        let previous = state
        state = .connecting
        lastErrorMessage = nil
        connectWasCancelled = false
        let task = Task { [connection] in try await connection.connect(serverURL: url) }
        connectTask = task
        defer { connectTask = nil }

        do {
            let names = try await task.value
            discoveryStrategy = ConductorDiscovery.strategy(forToolNames: names)
            settings.hasConnected = true
            state = .connected
        } catch {
            // Any error after a user cancel is the cancel.
            if connectWasCancelled || error as? ConductorConnectionError == .signInCancelled {
                state = previous
            } else {
                state = previous
                lastErrorMessage = apply(error).message
            }
        }
    }

    func cancelConnect() {
        guard let connectTask else { return }
        connectWasCancelled = true
        connectTask.cancel()
        connection.cancelConnect()
    }

    func disconnect() async {
        await abortConnect()
        await clearCredentials()
        settings.hasConnected = false
        state = settings.serverURL == nil ? .notConfigured : .disconnected
    }

    /// Cancels an in-flight sign-in and waits for it to unwind, so it can't
    /// save credentials after the caller clears them.
    private func abortConnect() async {
        guard let connectTask else { return }
        cancelConnect()
        _ = try? await connectTask.value
    }

    private func clearCredentials() async {
        do {
            try await connection.disconnect()
        } catch {
            lastErrorMessage = "Couldn't remove the saved Conductor sign-in."
        }
    }

    // MARK: - Saved chats

    @discardableResult
    func addTarget(fromLink raw: String) async -> Bool {
        guard !isAddingTarget else { return false }
        lastErrorMessage = nil

        let sessionId: String
        let linkWorkspaceId: String?
        switch ConductorLink.parse(raw) {
        case let .success(.session(id, workspaceId)):
            sessionId = id
            linkWorkspaceId = workspaceId
        case .success(.conductorIdOnly):
            lastErrorMessage = ConductorLink.conductorIdOnlyGuidance
            return false
        case .failure:
            lastErrorMessage = "Paste the link to the Conductor's chat (it starts with conductor://)."
            return false
        }
        guard let url = settings.serverURL else {
            lastErrorMessage = "Connect to Conductor first."
            return false
        }

        isAddingTarget = true
        defer { isAddingTarget = false }
        do {
            guard let info = try await connection.getSession(serverURL: url, id: sessionId) else {
                lastErrorMessage = "Whistle couldn't find that chat on this Mac."
                return false
            }
            markConnected()
            if !settings.targets.contains(where: { $0.id == info.id }) {
                let title = info.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                settings.targets.append(ConductorTarget(
                    sessionId: info.id,
                    workspaceId: info.workspaceId ?? linkWorkspaceId,
                    name: title.isEmpty ? "Conductor" : title
                ))
            }
            if settings.defaultTargetId == nil {
                settings.defaultTargetId = info.id
            }
            return true
        } catch {
            lastErrorMessage = apply(error).message
            return false
        }
    }

    func renameTarget(id: String, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = settings.targets.firstIndex(where: { $0.id == id }) else { return }
        settings.targets[index].name = name
    }

    func removeTarget(id: String) {
        var updated = settings
        updated.targets.removeAll { $0.id == id }
        if updated.defaultTargetId == id {
            updated.defaultTargetId = updated.targets.first?.id
        }
        settings = updated
    }

    func setDefaultTarget(id: String) {
        guard settings.targets.contains(where: { $0.id == id }) else { return }
        settings.defaultTargetId = id
    }

    // MARK: - Calls

    /// Surfaces unreachable / reauth early. Only updates `state`.
    func prepare() async {
        guard let url = settings.serverURL, settings.hasConnected, connectTask == nil else { return }
        do {
            try await connection.prepare(serverURL: url)
            markConnected()
        } catch {
            _ = apply(error)
        }
    }

    func send(text: String, messageId: String, to sessionId: String) async -> Result<Void, ConductorSendFailure> {
        guard let url = settings.serverURL else {
            return .failure(ConductorSendFailure(message: "Connect a Conductor to send this capture.", action: .openSettings))
        }
        do {
            try await connection.sendMessage(serverURL: url, sessionId: sessionId, messageId: messageId, text: text)
            markConnected()
            return .success(())
        } catch {
            return .failure(apply(error))
        }
    }

    private func markConnected() {
        guard connectTask == nil else { return }
        if !settings.hasConnected { settings.hasConnected = true }
        state = .connected
    }

    // MARK: - Errors

    /// Moves `state` to match `error` (unless a sign-in owns it) and returns
    /// what to tell the user.
    private func apply(_ error: Error) -> ConductorSendFailure {
        let failure: ConductorSendFailure
        var newState: ConductorConnectionState?
        switch error as? ConductorConnectionError {
        case .serverUnreachable:
            let message = "Can't reach Conductor. Check that it's running, that “Allow other apps to control "
                + "Conductor over MCP” is on, and that the address is current (copy it again from Conductor)."
            failure = .init(message: message, action: .retry)
            newState = .unreachable(message)
        case .remoteControlDisabled:
            let message = "Conductor refused the request. Turn on “Allow other apps to control Conductor "
                + "over MCP”, or copy the address again from Conductor."
            failure = .init(message: message, action: .openSettings)
            newState = .unreachable(message)
        case .reauthRequired:
            failure = .init(message: "Reconnect Whistle to Conductor.", action: .reconnect)
            newState = .reauthRequired
        case .notConnected:
            failure = .init(message: "Connect Whistle to Conductor.", action: .reconnect)
            newState = .disconnected
        case .registrationUnsupported:
            failure = .init(
                message: "This version of Conductor can't connect Whistle. Update Conductor and try again.",
                action: .openSettings
            )
        case let .discoveryFailed(detail):
            failure = .init(message: "Couldn't start sign-in with Conductor. \(detail)", action: .openSettings)
        case .signInCancelled:
            failure = .init(message: "Sign-in was cancelled.", action: .reconnect)
        case .signInTimedOut:
            failure = .init(message: "Sign-in timed out. Try again.", action: .reconnect)
        case let .authorizationFailed(detail):
            failure = .init(message: "Sign-in failed: \(detail)", action: .reconnect)
        case .toolUnavailable:
            failure = .init(message: "Update Conductor to use this feature.", action: .openSettings)
        case .toolError:
            failure = .init(
                message: "Conductor couldn't deliver to that chat. It may no longer be available.",
                action: .openSettings
            )
        case let .server(detail):
            failure = .init(message: "Conductor returned an error: \(detail)", action: .retry)
        case nil:
            failure = .init(message: "Couldn't talk to Conductor: \(error.localizedDescription)", action: .retry)
        }
        if let newState, connectTask == nil || state != .connecting {
            state = newState
        }
        return failure
    }

    private static func message(for error: ConductorServerAddress.AddressError) -> String {
        switch error {
        case .empty: return "Paste the address from Conductor's Remote control settings."
        case .invalidURL: return "That doesn't look like an address. Copy the address shown under “Allow other apps to control Conductor over MCP” in Conductor’s Remote control settings."
        case .notLoopback: return "Whistle only connects to Conductor on this Mac (127.0.0.1 or localhost)."
        case .missingPort: return "The address is missing its port. Copy the full address from Conductor’s Remote control settings."
        }
    }
}
