// OnboardingGatingTests.swift
// Plan U10 scenarios (all against fakes — no network, no TCC, no real
// Keychain), plus the SettingsWindow / TemplateEditor scenarios:
//   - Happy: connect -> pick -> permissions -> test capture -> upsell; no
//     Auth0 sign-in anywhere; completion flag persists.
//   - Edge: each permission denied on the combined screen -> wizard
//     proceeds with degraded messaging (only the Conductor steps gate).
//   - Error: connect failure -> inline error, step doesn't advance.
//   - Edge: state saved by the sign-in-first wizard migrates on load.
//   - Happy: template edit -> save calls templates.update; reset restores
//     the default.
//   - Happy: lint warns on a missing "How to end" contract block (the
//     "Clarifying questions:" marker heuristic), clears when present, and
//     never blocks saving.
//   - Edge: wizard killed/relaunched mid-flow -> resumes at the correct
//     step with earlier grants intact.
//   - Happy: screenshot upsell only after the first successful test
//     capture; declining doesn't block completion.

import AppKit
import XCTest
@testable import Whistle
@testable import WhistleCore

// MARK: - Fake ConvexService (scriptable settings/templates/validate/projects)

private final class FakeOnboardingConvexService: ConvexServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()

    // Scripted behavior
    var validateKeyResult: Result<Bool, Error> = .success(true)
    var projectsToYield: [Project] = []
    var settingsSnapshot = SettingsSnapshot(
        defaultProjectId: nil, agent: "claude", model: nil,
        screenshotsEnabled: true, hasKey: false, lastFour: nil
    )
    var settingsGetError: Error?
    static let defaultTemplateBody =
        "Default body.\n## How to end\n3. **\"Clarifying questions:\"** followed by a numbered list."
    var templateBody = FakeOnboardingConvexService.defaultTemplateBody
    private let defaultTemplateBody = FakeOnboardingConvexService.defaultTemplateBody

    /// Scripted result for `conductorSetAndValidateKey` (staging-keys plan
    /// U5) — the single atomic call both key-entry flows now make. `nil`
    /// (the default) derives a result from `validateKeyResult` above so
    /// existing scenarios that only script the plain bool keep working
    /// unchanged; set this explicitly to also control `environment` /
    /// `projectsChanged` / `error`.
    var setAndValidateKeyResult: Result<ConductorSetAndValidateResult, Error>?

    // Call tracking
    private(set) var setAndValidateKeyCalls: [String] = []
    private(set) var settingsUpdateCalls: [SettingsPatch] = []
    private(set) var templatesUpdateCalls: [String] = []
    private(set) var templatesResetCallCount = 0

    // MARK: users

    func usersEnsure() async throws -> String { "user-1" }

    var usersMeResult = UserSelfSnapshot(email: "nabeel@sparkcapital.com", authSubject: "auth0|july9")
    private(set) var usersMeCallCount = 0
    func usersMe() async throws -> UserSelfSnapshot {
        lock.lock(); usersMeCallCount += 1; lock.unlock()
        return usersMeResult
    }

    // MARK: settings

    func settingsGet() async throws -> SettingsSnapshot {
        lock.lock(); defer { lock.unlock() }
        if let settingsGetError { throw settingsGetError }
        return settingsSnapshot
    }

    func settingsUpdate(_ patch: SettingsPatch) async throws {
        lock.lock(); settingsUpdateCalls.append(patch); lock.unlock()
    }

    // MARK: conductor

    func conductorValidateKey() async throws -> Bool {
        return try validateKeyResult.get()
    }

    var validateKeyDetailedResult: Result<ConductorValidateResult, Error>?
    func conductorValidateKeyDetailed() async throws -> ConductorValidateResult {
        lock.lock(); let detailed = validateKeyDetailedResult; lock.unlock()
        if let detailed {
            return try detailed.get()
        }
        return ConductorValidateResult(ok: try validateKeyResult.get(), projectsChanged: false)
    }

    /// The atomic action both Onboarding and Settings now call. Server-side
    /// atomicity (KTD3) means a rejected key never reaches a separate
    /// "save" call — there is none — so this fake stores the key/environment
    /// into `settingsSnapshot` itself, only on `ok == true`.
    func conductorSetAndValidateKey(key: String) async throws -> ConductorSetAndValidateResult {
        lock.lock()
        setAndValidateKeyCalls.append(key)
        let scripted = setAndValidateKeyResult
        lock.unlock()

        let result: ConductorSetAndValidateResult
        if let scripted {
            result = try scripted.get()
        } else {
            let ok = try validateKeyResult.get()
            result = ok
                ? ConductorSetAndValidateResult(ok: true, environment: .prod, projectsChanged: false, error: nil)
                : ConductorSetAndValidateResult(
                    ok: false, environment: nil, projectsChanged: false,
                    error: "Conductor didn't accept that key. Check that you copied the whole key."
                )
        }

        if result.ok {
            lock.lock()
            settingsSnapshot.hasKey = true
            settingsSnapshot.lastFour = String(key.suffix(4))
            settingsSnapshot.environment = result.environment ?? .prod
            lock.unlock()
        }
        return result
    }

    func conductorRefreshProjects() async throws {}

    // MARK: orgs (multi-org plan)

    /// Backing store for `orgsList()` -- mutated by `orgAddKey`/`orgRemove`/
    /// `orgRename` below so a scenario can add a key, then reload the list
    /// and see it reflected, same as the real `orgs:*` actions/mutations.
    var orgKeysStore: [OrgKeyInfo] = []
    var orgsListError: Error?
    /// Scripted result for `orgAddKey`. `nil` (the default) derives a
    /// result from `validateKeyResult` the same way
    /// `conductorSetAndValidateKey` above does, so scenarios that only
    /// script the plain bool keep working unchanged.
    var orgAddKeyResult: Result<OrgAddKeyResult, Error>?
    var orgRemoveError: Error?
    var orgRenameError: Error?

    private(set) var orgAddKeyCalls: [(label: String, key: String)] = []
    private(set) var orgRemoveCalls: [String] = []
    private(set) var orgRenameCalls: [(orgId: String, label: String)] = []
    private var orgIdCounter = 0

    func orgsList() async throws -> [OrgKeyInfo] {
        lock.lock(); defer { lock.unlock() }
        if let orgsListError { throw orgsListError }
        return orgKeysStore
    }

    func orgAddKey(label: String, key: String) async throws -> OrgAddKeyResult {
        lock.lock()
        orgAddKeyCalls.append((label, key))
        let scripted = orgAddKeyResult
        orgIdCounter += 1
        let candidateOrgId = "org-\(orgIdCounter)"
        lock.unlock()

        let result: OrgAddKeyResult
        if let scripted {
            result = try scripted.get()
        } else {
            let ok = try validateKeyResult.get()
            result = ok
                ? OrgAddKeyResult(ok: true, orgId: candidateOrgId, environment: .prod, projectsChanged: false, error: nil)
                : OrgAddKeyResult(
                    ok: false,
                    error: "Conductor didn't accept that key. Check that you copied the whole key."
                )
        }

        if result.ok {
            lock.lock()
            let orgId = result.orgId ?? candidateOrgId
            orgKeysStore.append(OrgKeyInfo(
                orgId: orgId,
                label: label,
                displayName: label,
                lastFour: String(key.suffix(4)),
                environment: result.environment ?? .prod,
                createdAt: Date()
            ))
            settingsSnapshot.hasKey = true
            settingsSnapshot.lastFour = String(key.suffix(4))
            settingsSnapshot.environment = result.environment ?? .prod
            lock.unlock()
        }
        return result
    }

    func orgRemove(orgId: String) async throws {
        lock.lock()
        orgRemoveCalls.append(orgId)
        let error = orgRemoveError
        lock.unlock()
        if let error { throw error }
        lock.lock(); orgKeysStore.removeAll { $0.orgId == orgId }; lock.unlock()
    }

    func orgRename(orgId: String, label: String) async throws {
        lock.lock()
        orgRenameCalls.append((orgId, label))
        let error = orgRenameError
        lock.unlock()
        if let error { throw error }
        lock.lock()
        if let index = orgKeysStore.firstIndex(where: { $0.orgId == orgId }) {
            let old = orgKeysStore[index]
            orgKeysStore[index] = OrgKeyInfo(
                orgId: old.orgId,
                label: label,
                organizationName: old.organizationName,
                displayName: label,
                lastFour: old.lastFour,
                environment: old.environment,
                createdAt: old.createdAt
            )
        }
        lock.unlock()
    }

    // MARK: projects

    func projectsList() -> AsyncStream<[Project]> {
        let projects = lock.withGuard { projectsToYield }
        return AsyncStream { continuation in
            continuation.yield(projects)
            continuation.finish()
        }
    }

    // MARK: templates

    func templatesGet() async throws -> TemplateSnapshot {
        lock.lock(); defer { lock.unlock() }
        return TemplateSnapshot(body: templateBody, isCustomized: templateBody != defaultTemplateBody, updatedAt: Date())
    }

    func templatesUpdate(body: String) async throws {
        lock.lock(); templatesUpdateCalls.append(body); templateBody = body; lock.unlock()
    }

    func templatesReset() async throws {
        lock.lock(); templatesResetCallCount += 1; templateBody = defaultTemplateBody; lock.unlock()
    }

    // MARK: files / captures (unused stubs)

    func filesGenerateUploadUrl() async throws -> String { "https://example.convex.cloud/upload/fake" }
    func capturesCreate(_ input: CaptureCreateInput) async throws -> String { "server-\(input.clientId)" }
    func capturesListRecent(limit: Int) -> AsyncStream<[ServerCaptureRecord]> { AsyncStream { _ in } }
    func capturesList() async throws -> [ServerCaptureRecord] { [] }
    func capturesGet(id: String) async throws -> ServerCaptureRecord? { nil }
    func capturesRetry(id: String) async throws {}
    func capturesDeleteScreenshot(id: String) async throws {}
    func capturesMarkOpened(id: String) async throws {}
    func capturesArchive(id: String) async throws {}
}

extension NSLock {
    fileprivate func withGuard<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}

private struct StubError: Error {}

// MARK: - Test support

@MainActor
private enum OnboardingTestSupport {
    struct Wizard {
        let viewModel: OnboardingViewModel
        let conductor: ConductorController
        let transport: FakeConductorTransport
        let relaunches: () -> Int
    }

    /// Builds a fully-faked wizard. Defaults are the all-granted happy path.
    static func makeWizard(
        stateStore: OnboardingStateStoring = InMemoryOnboardingStateStore(),
        settings: InMemoryConductorSettingsStore = InMemoryConductorSettingsStore(),
        micGranted: Bool = true,
        speechStatus: @escaping @MainActor () -> PermissionState = { .granted },
        speechAvailability: SpeechModelAvailability = .available,
        screenRecordingRequestResult: Bool = false
    ) -> Wizard {
        let transport = FakeConductorTransport()
        let conductor = ConductorFixtures.controller(transport: transport, settings: settings)
        let permissions = OnboardingPermissions(
            micStatus: { micGranted ? .granted : .denied },
            requestMic: { micGranted },
            speechStatus: speechStatus,
            requestSpeech: { true },
            speechModelAvailability: { speechAvailability }
        )
        let relaunchCounter = Counter()
        let screenRecording = ScreenRecordingAccess(
            isGranted: { false },
            request: { screenRecordingRequestResult },
            openSystemSettings: {},
            relaunchApp: { relaunchCounter.increment() }
        )
        let viewModel = OnboardingViewModel(
            conductor: conductor,
            permissions: permissions,
            screenRecording: screenRecording,
            stateStore: stateStore
        )
        return Wizard(
            viewModel: viewModel, conductor: conductor, transport: transport,
            relaunches: { relaunchCounter.value }
        )
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withGuard { count } }
        func increment() { lock.withGuard { count += 1 } }
    }

    static func connect(_ viewModel: OnboardingViewModel) async {
        viewModel.addressInput = ConductorFixtures.address
        await viewModel.connectConductor()
    }

    /// Drives the wizard through the Conductor steps and permissions.
    static func advanceToTestCapture(_ viewModel: OnboardingViewModel) async {
        await connect(viewModel)
        viewModel.chatLinkInput = "conductor://workspace?id=ws-1&session=sess-1"
        await viewModel.addConductor()
        viewModel.continueFromPick()
        viewModel.continueFromPermissions()
    }
}

// MARK: - Onboarding gating tests

@MainActor
final class OnboardingGatingTests: XCTestCase {
    func testFreshWizardStartsAtConductorConnect() {
        let wizard = OnboardingTestSupport.makeWizard()

        XCTAssertEqual(wizard.viewModel.step, .conductorConnect)
        XCTAssertFalse(wizard.viewModel.isCompleted)
    }

    func testConnectStepAdvancesToPickOnceConnected() async {
        let wizard = OnboardingTestSupport.makeWizard()

        await OnboardingTestSupport.connect(wizard.viewModel)

        XCTAssertEqual(wizard.viewModel.step, .conductorPick)
    }

    func testConnectFailureStaysOnStepWithInlineError() async {
        let wizard = OnboardingTestSupport.makeWizard()
        wizard.transport.isUnreachable = true

        await OnboardingTestSupport.connect(wizard.viewModel)

        XCTAssertEqual(wizard.viewModel.step, .conductorConnect)
        XCTAssertNotNil(wizard.conductor.lastErrorMessage)
    }

    func testPickStepRequiresAValidatedConductorBeforeContinue() async {
        let wizard = OnboardingTestSupport.makeWizard()
        await OnboardingTestSupport.connect(wizard.viewModel)

        wizard.viewModel.continueFromPick()
        XCTAssertEqual(wizard.viewModel.step, .conductorPick)

        wizard.viewModel.chatLinkInput = "conductor://workspace?id=ws-1&session=unknown"
        await wizard.viewModel.addConductor()
        wizard.viewModel.continueFromPick()
        XCTAssertEqual(wizard.viewModel.step, .conductorPick)
    }

    func testPickAdvancesToPermissionsThenTestCapture() async {
        let wizard = OnboardingTestSupport.makeWizard()
        await OnboardingTestSupport.connect(wizard.viewModel)
        wizard.viewModel.chatLinkInput = "conductor://workspace?id=ws-1&session=sess-1"
        await wizard.viewModel.addConductor()

        wizard.viewModel.continueFromPick()
        XCTAssertEqual(wizard.viewModel.step, .permissions)
        wizard.viewModel.continueFromPermissions()
        XCTAssertEqual(wizard.viewModel.step, .testCapture)
        XCTAssertEqual(wizard.viewModel.conductorName, "Whistle Conductor")
    }

    func testWizardCompletesWithoutAuth0SignIn() async {
        let store = InMemoryOnboardingStateStore()
        let wizard = OnboardingTestSupport.makeWizard(stateStore: store)
        await OnboardingTestSupport.advanceToTestCapture(wizard.viewModel)

        var captureTriggered = false
        wizard.viewModel.onTriggerTestCapture = { captureTriggered = true }
        wizard.viewModel.startTestCapture()
        XCTAssertTrue(captureTriggered)
        wizard.viewModel.noteTestCaptureSubmitted()
        XCTAssertEqual(wizard.viewModel.step, .screenRecordingUpsell)
        wizard.viewModel.declineScreenshots()

        XCTAssertEqual(wizard.viewModel.step, .done)
        XCTAssertTrue(store.load().completed)
        XCTAssertEqual(OnboardingTestSupport.makeWizard(stateStore: store).viewModel.step, .done)
    }

    // MARK: Migration from the sign-in-first wizard

    func testLegacyMidWizardStateRestartsAtConductorConnectKeepingPermissionGrants() async {
        let store = InMemoryOnboardingStateStore(initial: OnboardingState(
            step: .screenRecordingUpsell, micGranted: true, speechGranted: true,
            testCaptureCompleted: true, flowVersion: nil
        ))

        let wizard = OnboardingTestSupport.makeWizard(stateStore: store)

        XCTAssertEqual(wizard.viewModel.step, .conductorConnect)
        XCTAssertEqual(wizard.viewModel.micState, .granted)
        XCTAssertEqual(wizard.viewModel.speechState, .granted)
        XCTAssertEqual(store.load().flowVersion, OnboardingState.currentFlowVersion)

        // The old test capture must not strand the new test-capture step.
        await OnboardingTestSupport.advanceToTestCapture(wizard.viewModel)
        wizard.viewModel.noteTestCaptureSubmitted()
        XCTAssertEqual(wizard.viewModel.step, .screenRecordingUpsell)
    }

    func testLegacyCompletedStateReopensForConductorSetupOnly() async throws {
        let json = #"{"step":"done","micGranted":true,"speechGranted":true,"testCaptureCompleted":true,"completed":true}"#
        let legacy = try JSONDecoder().decode(OnboardingState.self, from: Data(json.utf8))
        let store = InMemoryOnboardingStateStore(initial: legacy)

        let wizard = OnboardingTestSupport.makeWizard(stateStore: store)

        XCTAssertFalse(wizard.viewModel.isCompleted)
        XCTAssertTrue(wizard.viewModel.isConductorSetupOnly)
        XCTAssertEqual(wizard.viewModel.step, .conductorConnect)
        XCTAssertEqual(wizard.viewModel.micState, .granted)

        // connect -> pick -> straight to the test capture (no permissions),
        // and the test capture finishes the wizard (no screenshot upsell).
        await OnboardingTestSupport.connect(wizard.viewModel)
        wizard.viewModel.chatLinkInput = "conductor://workspace?id=ws-1&session=sess-1"
        await wizard.viewModel.addConductor()
        wizard.viewModel.continueFromPick()
        XCTAssertEqual(wizard.viewModel.step, .testCapture)

        wizard.viewModel.noteTestCaptureSubmitted()
        XCTAssertEqual(wizard.viewModel.step, .done)
        XCTAssertTrue(store.load().completed)
    }

    func testReturningUserCanSkipConductorSetup() throws {
        let json = #"{"step":"done","micGranted":true,"speechGranted":true,"testCaptureCompleted":true,"completed":true}"#
        let store = InMemoryOnboardingStateStore(initial: try JSONDecoder().decode(OnboardingState.self, from: Data(json.utf8)))
        let wizard = OnboardingTestSupport.makeWizard(stateStore: store)

        wizard.viewModel.skipConductorSetup()

        XCTAssertEqual(wizard.viewModel.step, .done)
        XCTAssertTrue(store.load().completed)
        // Finished on the current flow: never reopened again.
        XCTAssertTrue(store.load().migrated().completed)
    }

    func testNewUserCannotSkipConductorSetup() {
        let wizard = OnboardingTestSupport.makeWizard()

        wizard.viewModel.skipConductorSetup()

        XCTAssertEqual(wizard.viewModel.step, .conductorConnect)
        XCTAssertFalse(wizard.viewModel.isCompleted)
    }

    // MARK: Resume

    func testResumeOnConnectStepSkipsAheadWhenAlreadyConnected() {
        let wizard = OnboardingTestSupport.makeWizard(settings: InMemoryConductorSettingsStore(ConductorSettings(
            serverURL: URL(string: ConductorFixtures.address), hasConnected: true
        )))

        wizard.viewModel.resumeIfSatisfied()

        XCTAssertEqual(wizard.viewModel.step, .conductorPick)
    }

    func testWizardStateRoundTripsThroughPersistenceAcrossSimulatedRelaunch() async {
        let store = InMemoryOnboardingStateStore()
        let first = OnboardingTestSupport.makeWizard(stateStore: store, speechStatus: { .denied })
        await OnboardingTestSupport.connect(first.viewModel)
        first.viewModel.chatLinkInput = "conductor://workspace?id=ws-1&session=sess-1"
        await first.viewModel.addConductor()
        first.viewModel.continueFromPick()
        first.viewModel.refreshPermissionStatuses()

        let second = OnboardingTestSupport.makeWizard(stateStore: store)

        XCTAssertEqual(second.viewModel.step, .permissions)
        XCTAssertEqual(second.viewModel.micState, .granted)
        XCTAssertFalse(second.viewModel.isCompleted)
    }

    // MARK: Permissions never block

    func testDeniedPermissionsStillAdvance() async {
        let wizard = OnboardingTestSupport.makeWizard(micGranted: false, speechStatus: { .denied })

        await OnboardingTestSupport.advanceToTestCapture(wizard.viewModel)

        XCTAssertEqual(wizard.viewModel.step, .testCapture)
    }

    func testSpeechModelUnavailableSurfacesSystemSettingsGuidanceButDoesNotBlock() async {
        let wizard = OnboardingTestSupport.makeWizard(speechAvailability: .unavailableRequiresSystemSettings)

        await wizard.viewModel.checkSpeechModelAvailability()
        XCTAssertEqual(wizard.viewModel.speechModelAvailability, .unavailableRequiresSystemSettings)
        await OnboardingTestSupport.advanceToTestCapture(wizard.viewModel)

        XCTAssertEqual(wizard.viewModel.step, .testCapture)
    }

    func testWindowRegainingKeyStatusRefreshesStalePermissionRowOnlyOnPermissionsStep() async {
        final class Flag { var granted = false }
        let speech = Flag()
        let wizard = OnboardingTestSupport.makeWizard(speechStatus: { speech.granted ? .granted : .denied })
        let controller = OnboardingWindowController(viewModel: wizard.viewModel)
        let notification = Notification(name: NSWindow.didBecomeKeyNotification)
        await OnboardingTestSupport.connect(wizard.viewModel)
        wizard.viewModel.chatLinkInput = "conductor://workspace?id=ws-1&session=sess-1"
        await wizard.viewModel.addConductor()
        wizard.viewModel.continueFromPick()
        wizard.viewModel.refreshPermissionStatuses()
        XCTAssertEqual(wizard.viewModel.speechState, .denied)

        speech.granted = true
        controller.windowDidBecomeKey(notification)
        XCTAssertEqual(wizard.viewModel.speechState, .granted)

        wizard.viewModel.continueFromPermissions()
        speech.granted = false
        controller.windowDidBecomeKey(notification)
        XCTAssertEqual(wizard.viewModel.speechState, .granted)
    }

    // MARK: Upsell only after first successful test capture; declining never blocks

    func testUpsellGrantRequiringRelaunchOffersRelaunchAndPersistsProgress() async {
        let store = InMemoryOnboardingStateStore()
        let wizard = OnboardingTestSupport.makeWizard(stateStore: store)
        await OnboardingTestSupport.advanceToTestCapture(wizard.viewModel)
        XCTAssertFalse(wizard.viewModel.testCaptureCompleted)
        wizard.viewModel.noteTestCaptureSubmitted()

        wizard.viewModel.enableScreenshots()
        XCTAssertTrue(wizard.viewModel.needsRelaunchForScreenRecording)
        XCTAssertEqual(wizard.viewModel.step, .screenRecordingUpsell)
        wizard.viewModel.relaunchForScreenRecording()
        XCTAssertEqual(wizard.relaunches(), 1)

        let persisted = store.load()
        XCTAssertEqual(persisted.step, .screenRecordingUpsell)
        XCTAssertTrue(persisted.testCaptureCompleted)
        XCTAssertFalse(persisted.completed)
    }

    func testUpsellImmediateGrantCompletesWizard() async {
        let wizard = OnboardingTestSupport.makeWizard(screenRecordingRequestResult: true)
        await OnboardingTestSupport.advanceToTestCapture(wizard.viewModel)
        wizard.viewModel.noteTestCaptureSubmitted()

        wizard.viewModel.enableScreenshots()

        XCTAssertTrue(wizard.viewModel.screenRecordingGranted)
        XCTAssertEqual(wizard.viewModel.step, .done)
    }

    func testUserDefaultsStoreRoundTripsState() throws {
        let suiteName = "whistle-onboarding-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsOnboardingStateStore(defaults: defaults)
        XCTAssertEqual(store.load(), OnboardingState(), "missing data decodes to the initial state")

        let state = OnboardingState(step: .testCapture, micGranted: true, speechGranted: true)
        store.save(state)
        XCTAssertEqual(UserDefaultsOnboardingStateStore(defaults: defaults).load(), state)
    }
}

// MARK: - Settings tests (PRD F5.2)

@MainActor
final class SettingsViewModelTests: XCTestCase {
    private func makeViewModel(
        convex: FakeOnboardingConvexService = FakeOnboardingConvexService()
    ) -> (SettingsViewModel, FakeOnboardingConvexService, AuthController) {
        let auth = AuthController(
            authProvider: MockAuthProvider(),
            convexService: convex,
            breadcrumbStore: InMemoryAuthBreadcrumbStore()
        )
        return (SettingsViewModel(convex: convex, auth: auth), convex, auth)
    }

    func testAgentModelScreenshotAndDefaultProjectSavesCallSettingsUpdate() async throws {
        let (viewModel, convex, auth) = makeViewModel()
        await auth.signIn()
        await viewModel.load()

        await viewModel.saveAgent("codex")
        XCTAssertEqual(convex.settingsUpdateCalls.last?.agent, "codex")

        viewModel.model = "  gpt-5.3-codex  "
        await viewModel.saveModel()
        XCTAssertEqual(convex.settingsUpdateCalls.last?.model, .set("gpt-5.3-codex"))

        await viewModel.saveScreenshotsEnabled(false)
        XCTAssertEqual(convex.settingsUpdateCalls.last?.screenshotsEnabled, false)

        await viewModel.saveDefaultProject("proj-9")
        XCTAssertEqual(convex.settingsUpdateCalls.last?.defaultProjectId, .set("proj-9"))

        XCTAssertEqual(convex.settingsUpdateCalls.count, 4)
    }

    // MARK: - API key management (multi-org plan: labeled org keys)

    func testLoadPopulatesOrgKeysFromOrgsList() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgKeysStore = [
            OrgKeyInfo(orgId: "org-1", label: "Personal", displayName: "Personal", lastFour: "9xyz", environment: .prod, createdAt: Date())
        ]
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        XCTAssertEqual(viewModel.orgKeys.map(\.orgId), ["org-1"])
        XCTAssertEqual(viewModel.orgKeys.first?.displayName, "Personal")
    }

    func testAddKeySuccessAppendsOrgKeyAndClearsFormAndSetsSuccessState() async throws {
        let (viewModel, convex, auth) = makeViewModel()
        await auth.signIn()
        await viewModel.load()
        XCTAssertTrue(viewModel.orgKeys.isEmpty)

        viewModel.newKeyLabel = "Personal"
        viewModel.newKeyInput = "ck_new_key_7890"
        await viewModel.addKey()

        // Single atomic call (multi-org plan, mirroring the old single-key
        // `conductorSetAndValidateKey`'s KTD3 atomicity) -- probes then
        // stores, only on acceptance.
        XCTAssertEqual(convex.orgAddKeyCalls.map(\.key), ["ck_new_key_7890"])
        XCTAssertEqual(convex.orgAddKeyCalls.map(\.label), ["Personal"])
        XCTAssertEqual(viewModel.keyAddSucceeded, true)
        XCTAssertTrue(viewModel.newKeyInput.isEmpty, "key input clears after a successful add")
        XCTAssertTrue(viewModel.newKeyLabel.isEmpty, "label input clears after a successful add")
        XCTAssertEqual(viewModel.orgKeys.map(\.lastFour), ["7890"])
    }

    func testAddKeyFailureSetsStatusMessageAndDoesNotClearField() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgAddKeyResult = .success(
            OrgAddKeyResult(ok: false, error: "Conductor didn't accept that key. Check that you copied the whole key.")
        )
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        viewModel.newKeyInput = "ck_revoked"
        await viewModel.addKey()

        XCTAssertEqual(viewModel.keyAddSucceeded, false)
        XCTAssertEqual(viewModel.keyStatusMessage, "Conductor didn't accept that key. Check that you copied the whole key.")
        XCTAssertEqual(viewModel.newKeyInput, "ck_revoked", "a rejected key's input is left in place so the user can correct/retry")
        XCTAssertTrue(viewModel.orgKeys.isEmpty, "a rejected key must never be stored")
    }

    func testAddKeyCanWarnWhenProjectSetChanged() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgAddKeyResult = .success(
            OrgAddKeyResult(ok: true, orgId: "org-1", environment: .prod, projectsChanged: true, error: nil)
        )
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        viewModel.newKeyInput = "ck_new_key_7890"
        await viewModel.addKey()

        XCTAssertEqual(viewModel.keyAddSucceeded, true)
        XCTAssertTrue(viewModel.keyProjectsChanged)
    }

    func testRemoveKeyRemovesRowFromOrgKeys() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgKeysStore = [
            OrgKeyInfo(orgId: "org-1", label: "Personal", displayName: "Personal", lastFour: "aaaa", environment: .prod, createdAt: Date()),
            OrgKeyInfo(orgId: "org-2", label: "Work", displayName: "Work", lastFour: "bbbb", environment: .prod, createdAt: Date())
        ]
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()
        XCTAssertEqual(viewModel.orgKeys.count, 2)

        await viewModel.removeKey(orgId: "org-1")

        XCTAssertEqual(convex.orgRemoveCalls, ["org-1"])
        XCTAssertEqual(viewModel.orgKeys.map(\.orgId), ["org-2"])
    }

    func testRenameKeyUpdatesTheRowsLabel() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgKeysStore = [
            OrgKeyInfo(orgId: "org-1", label: "Personal", displayName: "Personal", lastFour: "aaaa", environment: .prod, createdAt: Date())
        ]
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        await viewModel.renameKey(orgId: "org-1", label: "Side Project")

        XCTAssertEqual(convex.orgRenameCalls.map(\.label), ["Side Project"])
        XCTAssertEqual(viewModel.orgKeys.first?.label, "Side Project")
        XCTAssertEqual(viewModel.keyAddSucceeded, true, "a successful rename is itself the unified status's last outcome")
    }

    // MARK: F8: unified last-action status -- a failed remove/rename must
    // never leave a stale success checkmark, and a stale success message
    // from an EARLIER action must not survive a later failure.

    func testRemoveKeyFailureSetsFailureStatusAndDoesNotShowSuccess() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgKeysStore = [
            OrgKeyInfo(orgId: "org-1", label: "Personal", displayName: "Personal", lastFour: "aaaa", environment: .prod, createdAt: Date())
        ]
        convex.orgRemoveError = StubError()
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        await viewModel.removeKey(orgId: "org-1")

        XCTAssertEqual(viewModel.keyAddSucceeded, false)
        XCTAssertEqual(viewModel.keyStatusMessage, "Couldn't remove that key. Check your connection and try again.")
        XCTAssertEqual(viewModel.orgKeys.map(\.orgId), ["org-1"], "a failed remove must not drop the row client-side")
    }

    func testRenameKeyFailureSetsFailureStatusAndDoesNotShowSuccess() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgKeysStore = [
            OrgKeyInfo(orgId: "org-1", label: "Personal", displayName: "Personal", lastFour: "aaaa", environment: .prod, createdAt: Date())
        ]
        convex.orgRenameError = StubError()
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        await viewModel.renameKey(orgId: "org-1", label: "Side Project")

        XCTAssertEqual(viewModel.keyAddSucceeded, false)
        XCTAssertEqual(viewModel.keyStatusMessage, "Couldn't rename that key. Check your connection and try again.")
        XCTAssertEqual(viewModel.orgKeys.first?.label, "Personal", "a failed rename must not relabel the row client-side")
    }

    func testSuccessfulAddFollowedByFailedRemoveDoesNotRetainSuccessMessage() async throws {
        let convex = FakeOnboardingConvexService()
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        viewModel.newKeyInput = "ck_new_key_7890"
        await viewModel.addKey()
        XCTAssertEqual(viewModel.keyStatusMessage, "Key saved and validated.")
        XCTAssertEqual(viewModel.keyAddSucceeded, true)

        let orgId = viewModel.orgKeys.first!.orgId
        convex.orgRemoveError = StubError()
        await viewModel.removeKey(orgId: orgId)

        XCTAssertEqual(viewModel.keyAddSucceeded, false)
        XCTAssertNotEqual(viewModel.keyStatusMessage, "Key saved and validated.", "the earlier action's success message must not survive a later failure")
        XCTAssertEqual(viewModel.keyStatusMessage, "Couldn't remove that key. Check your connection and try again.")
    }

    func testReloadOrgKeysFailureKeepsPreviouslyLoadedKeysAndSetsErrorStatus() async throws {
        let convex = FakeOnboardingConvexService()
        convex.orgKeysStore = [
            OrgKeyInfo(orgId: "org-1", label: "Personal", displayName: "Personal", lastFour: "aaaa", environment: .prod, createdAt: Date())
        ]
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()
        XCTAssertEqual(viewModel.orgKeys.map(\.orgId), ["org-1"])

        // A later reload (e.g. triggered by a mutation's post-success
        // refresh) hits a transient failure -- the already-loaded list must
        // survive, not be wiped to empty.
        convex.orgsListError = StubError()
        await viewModel.load()

        XCTAssertEqual(viewModel.orgKeys.map(\.orgId), ["org-1"], "a transient orgs:list failure must not wipe the previously loaded list")
        XCTAssertEqual(viewModel.keyAddSucceeded, false)
        XCTAssertNotNil(viewModel.keyStatusMessage)
    }

    func testLoadWhileSignedOutDoesNotSetLoadError() async throws {
        let convex = FakeOnboardingConvexService()
        convex.settingsGetError = StubError()
        let (viewModel, _, _) = makeViewModel(convex: convex)

        await viewModel.load()

        XCTAssertNil(viewModel.loadError)
    }

    func testSignOutTransitionsAuthToSignedOut() async throws {
        let (viewModel, _, auth) = makeViewModel()
        await auth.signIn()
        XCTAssertEqual(auth.state, .signedIn)

        await viewModel.signOut()
        XCTAssertEqual(auth.state, .signedOut)
    }

    func testSignInDelegatesToAuthAndPublishesTheNewState() async throws {
        let (viewModel, _, _) = makeViewModel()
        XCTAssertEqual(viewModel.authState, .signedOut)

        await viewModel.signIn()

        try await Whistle_waitUntil { viewModel.authState == .signedIn }
        XCTAssertEqual(viewModel.authState, .signedIn)
    }

    // MARK: Account identity display (canonical-accounts plan §4)

    func testSignedInIdentityShowsEmailAndConnectionLabelFromUsersMe() async throws {
        let convex = FakeOnboardingConvexService()
        convex.usersMeResult = UserSelfSnapshot(email: "nabeel@sparkcapital.com", authSubject: "auth0|july9")
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        XCTAssertEqual(viewModel.signedInDisplayName, "nabeel@sparkcapital.com")
        XCTAssertEqual(viewModel.signedInConnectionLabel, "Email & password")
        XCTAssertEqual(convex.usersMeCallCount, 1)
    }

    func testSignedInIdentityFallsBackToAuthSubjectWhenEmailAbsent() async throws {
        let convex = FakeOnboardingConvexService()
        convex.usersMeResult = UserSelfSnapshot(
            email: nil, authSubject: "github|12345678"
        )
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()
        await viewModel.load()

        XCTAssertEqual(viewModel.signedInDisplayName, "github|12345678")
        XCTAssertEqual(viewModel.signedInConnectionLabel, "GitHub")
    }

    func testConnectionLabelMapsKnownPrefixesAndFallsBackToRawPrefix() async throws {
        let convex = FakeOnboardingConvexService()
        let (viewModel, _, auth) = makeViewModel(convex: convex)
        await auth.signIn()

        convex.usersMeResult = UserSelfSnapshot(email: "a@b.com", authSubject: "google-oauth2|999")
        await viewModel.load()
        XCTAssertEqual(viewModel.signedInConnectionLabel, "Google")

        convex.usersMeResult = UserSelfSnapshot(email: "a@b.com", authSubject: "some-other-idp|999")
        await viewModel.load()
        XCTAssertEqual(viewModel.signedInConnectionLabel, "some-other-idp")
    }

    func testDevSignInSkipsIdentityLookupAndLeavesFieldsEmpty() async throws {
        let convex = FakeOnboardingConvexService()
        let auth = AuthController(
            authProvider: MockAuthProvider(),
            convexService: convex,
            breadcrumbStore: InMemoryAuthBreadcrumbStore(),
            isDevSignIn: true
        )
        let viewModel = SettingsViewModel(convex: convex, auth: auth)
        await auth.signIn()
        await viewModel.load()

        XCTAssertEqual(convex.usersMeCallCount, 0, "dev sign-in never calls users:me")
        XCTAssertEqual(viewModel.signedInDisplayName, "")
    }
}

// MARK: - Template editor tests (PRD F5.2/F5.3)

@MainActor
final class TemplateEditorTests: XCTestCase {
    func testTemplateEditSaveCallsTemplatesUpdate() async throws {
        let convex = FakeOnboardingConvexService()
        let viewModel = TemplateEditorViewModel(convex: convex)
        await viewModel.load()

        viewModel.body += "\n\nCustom instructions."
        await viewModel.save()

        XCTAssertEqual(convex.templatesUpdateCalls.count, 1)
        XCTAssertTrue(convex.templatesUpdateCalls[0].hasSuffix("Custom instructions."))
        XCTAssertTrue(viewModel.isCustomized)
    }

    func testResetRestoresDefaultBody() async throws {
        let convex = FakeOnboardingConvexService()
        let viewModel = TemplateEditorViewModel(convex: convex)
        await viewModel.load()
        let defaultBody = viewModel.body

        viewModel.body = "totally rewritten"
        await viewModel.save()
        XCTAssertEqual(viewModel.body, "totally rewritten")

        await viewModel.reset()
        XCTAssertEqual(convex.templatesResetCallCount, 1)
        XCTAssertEqual(viewModel.body, defaultBody, "reset restores the default template body")
    }

    func testLintWarnsOnMissingContractBlockAndClearsWhenRestored() async throws {
        let convex = FakeOnboardingConvexService()
        let viewModel = TemplateEditorViewModel(convex: convex)
        await viewModel.load()

        // Default template carries the "How to end" contract block.
        XCTAssertNil(viewModel.lintWarning)

        // Removing the "Clarifying questions:" marker (the heuristic per
        // PRD F5.2) triggers the inline warning...
        viewModel.body = "Plan this idea thoroughly. End however you like."
        XCTAssertNotNil(viewModel.lintWarning)

        // ...and saving is STILL allowed (warn, don't block); the warning
        // persists after the save.
        await viewModel.save()
        XCTAssertEqual(convex.templatesUpdateCalls.count, 1)
        XCTAssertNotNil(viewModel.lintWarning, "warning persists until the block is restored")

        // Restoring the marker clears the warning live.
        viewModel.body += "\n\nEnd with \"Clarifying questions:\" followed by a numbered list."
        XCTAssertNil(viewModel.lintWarning)
    }

    func testLintHeuristicDirectly() {
        XCTAssertNil(TemplateLint.warning(for: "…\nClarifying questions:\n1. …"))
        XCTAssertNotNil(TemplateLint.warning(for: "no contract block here"))
        XCTAssertNotNil(TemplateLint.warning(for: "clarifying questions:"), "marker match is case-sensitive — the pipeline greps the exact form")
    }

    func testPreviewRendersThroughWhistleCoreTemplatePreview() async throws {
        let convex = FakeOnboardingConvexService()
        convex.templateBody = "Project: {{project_name}}\n{{#if screenshot_url}}Shot: {{screenshot_url}}{{/if}}\n> {{transcript}}\n\nClarifying questions:"
        let viewModel = TemplateEditorViewModel(convex: convex)
        await viewModel.load()

        let preview = viewModel.preview()
        XCTAssertTrue(preview.contains("Project: whistle"))
        XCTAssertTrue(preview.contains("Shot: https://"), "sample vars include a screenshot URL, so the {{#if}} block renders")
        XCTAssertFalse(preview.contains("{{transcript}}"), "variables are substituted, not left literal")
    }
}
