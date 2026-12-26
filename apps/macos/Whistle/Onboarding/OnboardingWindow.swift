// OnboardingWindow.swift
// First-run wizard, Conductor-first (PRD F5.1):
//
//   (1) connect Conductor             — hard gate (ConductorSetupStep.swift)
//   (2) pick a Conductor chat         — hard gate
//   (3) ONE combined mic+speech screen — never blocks (PermissionStep.swift)
//   (4) guided test capture            — hotkey affordance inline, not a step
//   (5) screen-recording upsell        — AFTER the first successful test
//                                        capture; non-blocking (§4.3 relaunch
//                                        handling)
//
// Cloud planning (sign-in, API keys, default project) is set up in Settings.
//
// Wizard progress (current step + per-permission grant state) persists
// across app relaunch (PRD F5.1: the screen-recording grant can itself
// force a relaunch; any relaunch mid-wizard must not lose progress).
// @MainActor per TECH-SPEC §4.1's concurrency map.

import AppKit
import KeyboardShortcuts
import SwiftUI
import WhistleCore

// MARK: - Wizard steps

/// The F5.1 steps. `signIn`, `apiKey` and `projectSelection` are no longer
/// reached; they stay so persisted state still decodes. Raw values are the persistence format — do not
/// renumber/rename without a migration thought.
public enum OnboardingStep: String, Codable, Equatable, CaseIterable, Sendable {
    case conductorConnect
    case conductorPick
    case signIn
    case permissions
    case apiKey
    case projectSelection
    case testCapture
    case screenRecordingUpsell
    case done
}

// MARK: - Persisted wizard state

/// Everything the wizard needs to resume exactly where it left off after a
/// relaunch: the current step plus per-permission grant state (PRD F5.1).
public struct OnboardingState: Codable, Equatable, Sendable {
    public var step: OnboardingStep
    public var micGranted: Bool
    public var speechGranted: Bool
    public var testCaptureCompleted: Bool
    public var completed: Bool
    /// `nil` in state saved by the sign-in-first wizard.
    public var flowVersion: Int?
    /// Set when a user who finished the older wizard is brought back for the
    /// Conductor setup only: connect -> pick -> test capture -> done, with a
    /// "Not now" escape. `nil` in older state.
    public var conductorSetupOnly: Bool?

    public static let currentFlowVersion = 2

    public init(
        step: OnboardingStep = .conductorConnect,
        micGranted: Bool = false,
        speechGranted: Bool = false,
        testCaptureCompleted: Bool = false,
        completed: Bool = false,
        flowVersion: Int? = OnboardingState.currentFlowVersion,
        conductorSetupOnly: Bool? = nil
    ) {
        self.step = step
        self.micGranted = micGranted
        self.speechGranted = speechGranted
        self.testCaptureCompleted = testCaptureCompleted
        self.completed = completed
        self.flowVersion = flowVersion
        self.conductorSetupOnly = conductorSetupOnly
    }

    /// Moves state saved by the older (sign-in-first) wizard onto this flow.
    /// Unfinished: restart at the new first step, keeping permission grants.
    /// Finished: reopen once for the Conductor setup only -- otherwise people
    /// who already onboarded would never see it.
    public func migrated() -> OnboardingState {
        guard flowVersion != Self.currentFlowVersion else { return self }
        var state = self
        state.step = .conductorConnect
        state.flowVersion = Self.currentFlowVersion
        if completed {
            state.completed = false
            state.conductorSetupOnly = true
        }
        return state
    }
}

/// Persistence seam for wizard progress (plan U10: "UserDefaults/file —
/// spec requires it"). `UserDefaultsOnboardingStateStore` is the shipping
/// implementation; tests use `InMemoryOnboardingStateStore` (and can share
/// one instance across two view models to simulate a relaunch).
public protocol OnboardingStateStoring: AnyObject {
    func load() -> OnboardingState
    func save(_ state: OnboardingState)
}

public final class UserDefaultsOnboardingStateStore: OnboardingStateStoring {
    public static let key = "WhistleOnboardingState"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> OnboardingState {
        guard let data = defaults.data(forKey: Self.key),
              let state = try? JSONDecoder().decode(OnboardingState.self, from: data)
        else {
            return OnboardingState()
        }
        return state
    }

    public func save(_ state: OnboardingState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

public final class InMemoryOnboardingStateStore: OnboardingStateStoring {
    private var state: OnboardingState

    public init(initial: OnboardingState = OnboardingState()) {
        self.state = initial
    }

    public func load() -> OnboardingState { state }
    public func save(_ state: OnboardingState) { self.state = state }
}

// MARK: - View model

@MainActor
public final class OnboardingViewModel: ObservableObject {
    // MARK: Published wizard state

    @Published public private(set) var step: OnboardingStep
    @Published public private(set) var micState: PermissionState = .notDetermined
    @Published public private(set) var speechState: PermissionState = .notDetermined
    @Published public private(set) var speechModelAvailability: SpeechModelAvailability?

    // Step 1 (connect)
    @Published public var addressInput: String = ""
    // Step 2 (pick)
    @Published public var chatLinkInput: String = ""

    // Step 6 (screen-recording upsell)
    @Published public private(set) var screenRecordingGranted = false
    @Published public private(set) var needsRelaunchForScreenRecording = false

    /// True once the wizard has fully completed (persisted — the app shows
    /// the wizard on first run only).
    public var isCompleted: Bool { state.completed }

    /// A returning user seeing only the Conductor setup (see
    /// `OnboardingState.conductorSetupOnly`).
    public var isConductorSetupOnly: Bool { state.conductorSetupOnly == true }

    /// Whether the test capture has been submitted at least once — gates
    /// the screenshot upsell (PRD F5.1 step 6: AFTER first successful test
    /// capture, not before).
    public var testCaptureCompleted: Bool { state.testCaptureCompleted }

    /// Wired by `OnboardingWindowController`/`AppDelegate` to
    /// `CapturePanelController.trigger()` — the guided test capture uses
    /// the REAL capture panel (plan U10).
    public var onTriggerTestCapture: () -> Void = {}

    /// Wired to open Settings ("change" next to the hotkey line, and the
    /// cloud planning link on the last screen).
    public var onOpenSettings: (SettingsSection) -> Void = { _ in }

    /// Fires when the wizard reaches `.done` so the window can close.
    public var onCompleted: () -> Void = {}

    // MARK: Dependencies

    let conductor: ConductorController
    private let permissions: OnboardingPermissions
    private let screenRecording: ScreenRecordingAccess
    private let stateStore: any OnboardingStateStoring

    private var state: OnboardingState {
        didSet { stateStore.save(state) }
    }

    init(
        conductor: ConductorController,
        permissions: OnboardingPermissions,
        screenRecording: ScreenRecordingAccess,
        stateStore: any OnboardingStateStoring
    ) {
        self.conductor = conductor
        self.permissions = permissions
        self.screenRecording = screenRecording
        self.stateStore = stateStore

        // Resume exactly where a prior run left off (PRD F5.1 persistence
        // requirement) — including per-permission grant state.
        let loaded = stateStore.load()
        let restored = loaded.migrated()
        if restored != loaded { stateStore.save(restored) }
        self.state = restored
        self.step = restored.completed ? .done : restored.step
        self.micState = restored.micGranted ? .granted : .notDetermined
        self.speechState = restored.speechGranted ? .granted : .notDetermined
        self.screenRecordingGranted = screenRecording.isGranted()
        self.addressInput = conductor.serverAddress
    }

    // MARK: Step 1 — connect Conductor (hard gate)

    public func connectConductor() async {
        guard await conductor.setServerAddress(addressInput) else { return }
        await conductor.connect()
        if step == .conductorConnect, conductor.state == .connected {
            advance(to: .conductorPick)
        }
    }

    /// Skips whatever an earlier run already satisfied, when the window
    /// appears.
    public func resumeIfSatisfied() {
        if step == .conductorConnect, conductor.state == .connected {
            advance(to: .conductorPick)
        }
        if step == .conductorPick, !conductor.targets.isEmpty {
            advance(to: isConductorSetupOnly ? .testCapture : .permissions)
        }
    }

    // MARK: Step 2 — pick a Conductor chat (hard gate)

    public func addConductor() async {
        if await conductor.addTarget(fromLink: chatLinkInput) {
            chatLinkInput = ""
        }
    }

    public func continueFromPick() {
        guard step == .conductorPick, !conductor.targets.isEmpty else { return }
        advance(to: isConductorSetupOnly ? .testCapture : .permissions)
    }

    /// "Not now" for a returning user: they already use Whistle, so the
    /// Conductor setup must never trap them. Settings -> Conductor stays.
    public func skipConductorSetup() {
        guard isConductorSetupOnly else { return }
        complete()
    }

    /// Where the test capture will land.
    public var conductorName: String { conductor.defaultTarget?.name ?? "your Conductor" }

    // MARK: Step 3 — combined permissions (never blocks)

    public func refreshPermissionStatuses() {
        micState = permissions.micStatus()
        speechState = permissions.speechStatus()
        persistPermissionGrants()
    }

    public func requestMicAccess() async {
        let granted = await permissions.requestMic()
        micState = granted ? .granted : .denied
        persistPermissionGrants()
    }

    public func requestSpeechAccess() async {
        let granted = await permissions.requestSpeech()
        speechState = granted ? .granted : .denied
        persistPermissionGrants()
    }

    public func checkSpeechModelAvailability() async {
        speechModelAvailability = await permissions.speechModelAvailability()
    }

    /// Continue is ALWAYS allowed from the permission screen — denied
    /// permissions degrade (type-only capture) but never block (PRD F5.1 /
    /// plan U10: wizard never hard-blocks except the Conductor steps).
    public func continueFromPermissions() {
        persistPermissionGrants()
        advance(to: .testCapture)
    }

    private func persistPermissionGrants() {
        state.micGranted = micState == .granted
        state.speechGranted = speechState == .granted
    }

    // MARK: Step 4 — guided test capture

    /// The current hotkey, rendered on the test-capture screen ("Your
    /// hotkey is ⌥⇧W — change").
    public var hotkeyDescription: String {
        KeyboardShortcuts.getShortcut(for: .triggerCapture).map(String.init(describing:)) ?? "⌥⇧W"
    }

    public func startTestCapture() {
        onTriggerTestCapture()
    }

    /// Wired to the capture panel's submit callback: the first successful
    /// test capture unlocks the screenshot upsell (PRD F5.1 step 6 — after,
    /// not before).
    public func noteTestCaptureSubmitted() {
        // A migrated wizard may already have the flag set from the old flow.
        state.testCaptureCompleted = true
        if step == .testCapture {
            if isConductorSetupOnly {
                complete()
            } else {
                advance(to: .screenRecordingUpsell)
            }
        }
    }

    // MARK: Step 5 — screen-recording upsell (non-blocking)

    public func refreshScreenRecordingStatus() {
        screenRecordingGranted = screenRecording.isGranted()
    }

    /// "Add screenshots to future captures": one-shot
    /// `CGRequestScreenCaptureAccess()`. If the grant doesn't take effect
    /// immediately (macOS typically requires a relaunch, §4.3), surface the
    /// System Settings deep link + Relaunch affordance instead of blocking.
    public func enableScreenshots() {
        let grantedNow = screenRecording.request()
        screenRecordingGranted = grantedNow || screenRecording.isGranted()
        if screenRecordingGranted {
            complete()
        } else {
            needsRelaunchForScreenRecording = true
        }
    }

    public func openScreenRecordingSystemSettings() {
        screenRecording.openSystemSettings()
    }

    /// "Relaunch now" (§4.3). Wizard state (including
    /// `testCaptureCompleted`) is already persisted, so the relaunched app
    /// resumes at this step and can finish.
    public func relaunchForScreenRecording() {
        screenRecording.relaunchApp()
    }

    /// Declining the upsell never blocks completion (plan U10 scenario).
    public func declineScreenshots() {
        complete()
    }

    public func finishUpsell() {
        complete()
    }

    private func complete() {
        state.completed = true
        state.step = .done
        step = .done
        onCompleted()
    }

    // MARK: Advancement + persistence

    private func advance(to next: OnboardingStep) {
        step = next
        state.step = next
    }
}

// MARK: - Wizard view

struct OnboardingView: View {
    @ObservedObject var viewModel: OnboardingViewModel

    var body: some View {
        // The stack keeps `onAppear` to the window appearing, not each step.
        VStack(spacing: 0) {
            switch viewModel.step {
            // The legacy cases are migrated away on load.
            case .conductorConnect, .signIn, .apiKey, .projectSelection:
                ConductorConnectStep(viewModel: viewModel, conductor: viewModel.conductor)
            case .conductorPick:
                ConductorPickStep(viewModel: viewModel, conductor: viewModel.conductor)
            case .permissions:
                PermissionStepView(viewModel: viewModel)
            case .testCapture:
                testCaptureStep
            case .screenRecordingUpsell:
                upsellStep
            case .done:
                doneStep
            }
        }
        .frame(width: 480, height: 420)
        .onAppear { viewModel.resumeIfSatisfied() }
    }

    private var testCaptureStep: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "mic.circle")
                .font(.system(size: 40))
            Text("Try a capture")
                .font(.title2.bold())
            Text("Speak or type a quick idea, then press ⏎. It lands in \(viewModel.conductorName)'s chat.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)

            Button("Start test capture") {
                viewModel.startTestCapture()
            }
            .keyboardShortcut(.defaultAction)

            // One-line hotkey affordance, not a dedicated step (PRD F5.1).
            HStack(spacing: 4) {
                Text("Your hotkey is \(viewModel.hotkeyDescription) —")
                    .foregroundStyle(.secondary)
                Button("change") { viewModel.onOpenSettings(.general) }
                    .buttonStyle(.link)
            }
            .font(.callout)
            Spacer()
        }
        .padding(24)
    }

    private var upsellStep: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 40))
            Text("Add screenshots to future captures")
                .font(.title2.bold())
            Text("Whistle can grab what's on screen at the instant you capture, so the agent sees what you saw. Requires the Screen Recording permission — you can always skip this.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)

            Text("Screenshots are attached to cloud planning captures. Conductors receive text only.")
                .multilineTextAlignment(.center)
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)

            if viewModel.screenRecordingGranted {
                Label("Screen recording enabled", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("Finish") { viewModel.finishUpsell() }
                    .keyboardShortcut(.defaultAction)
            } else if viewModel.needsRelaunchForScreenRecording {
                Text("macOS applies this permission on next launch.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Open System Settings") {
                        viewModel.openScreenRecordingSystemSettings()
                    }
                    Button("Relaunch now") {
                        viewModel.relaunchForScreenRecording()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Button("Skip for now") { viewModel.declineScreenshots() }
                    .buttonStyle(.link)
            } else {
                Button("Add screenshots") { viewModel.enableScreenshots() }
                    .keyboardShortcut(.defaultAction)
                Button("Skip for now") { viewModel.declineScreenshots() }
                    .buttonStyle(.link)
            }
            Spacer()
        }
        .padding(24)
        .onAppear { viewModel.refreshScreenRecordingStatus() }
    }

    private var doneStep: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 40))
                .foregroundStyle(.green)
            Text("You're all set")
                .font(.title2.bold())
            Text("Hit \(viewModel.hotkeyDescription) any time an idea strikes.")
                .foregroundStyle(.secondary)
            Button("Also create cloud planning workspaces — set up in Settings") {
                viewModel.onOpenSettings(.account)
            }
            .buttonStyle(.link)
            .font(.callout)
            Spacer()
        }
        .padding(24)
    }
}

// MARK: - Window controller

@MainActor
public final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    var isWindowVisible: Bool { window?.isVisible == true }
    public let viewModel: OnboardingViewModel

    init(viewModel: OnboardingViewModel) {
        self.viewModel = viewModel
        super.init()
        viewModel.onCompleted = { [weak self] in
            // Leave "You're all set" (and its Settings link) up long enough
            // to click, then close.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                self?.close()
            }
        }
    }

    public func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingView(rootView: OnboardingView(viewModel: viewModel))
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = "Welcome to Whistle"
        newWindow.contentView = hosting
        newWindow.center()
        newWindow.isReleasedWhenClosed = false
        newWindow.delegate = self
        self.window = newWindow

        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func close() {
        window?.orderOut(nil)
        window = nil
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        // Fix #5: the permissions step's live-status rows are populated via
        // a one-shot `.task` when the SwiftUI view first appears, which
        // goes stale if the user grants mic/speech access in System
        // Settings and switches back to this (already-created) window --
        // it never gets recreated, so `.task` never reruns. Refreshing on
        // every refocus keeps the row honest without needing a poll timer.
        guard viewModel.step == .permissions else { return }
        viewModel.refreshPermissionStatuses()
    }
}
