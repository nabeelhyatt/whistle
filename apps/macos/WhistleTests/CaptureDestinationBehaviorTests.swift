// Conductor destination behaviour of the capture panel.

import XCTest
@testable import Whistle
@testable import WhistleCore

/// Records sends and answers them; `hold` parks a send until released.
@MainActor
private final class SendRecorder {
    var calls: [(sessionId: String, messageId: String, text: String)] = []
    var result: Result<Void, ConductorSendFailure> = .success(())
    var hold = false
    private var pending: [CheckedContinuation<Void, Never>] = []

    func send(_ sessionId: String, _ messageId: String, _ text: String) async -> Result<Void, ConductorSendFailure> {
        calls.append((sessionId, messageId, text))
        if hold {
            await withCheckedContinuation { pending.append($0) }
        }
        return result
    }

    func release() {
        hold = false
        pending.forEach { $0.resume() }
        pending = []
    }
}

@MainActor
final class CaptureDestinationBehaviorTests: XCTestCase {
    private let project = Project(id: "proj-1", name: "Project One", gitRemote: "git@example.com:one.git")
    private var store: CaptureStore!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whistle-destination-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = try CaptureStore(
            path: tempDir.appendingPathComponent("test.sqlite").path,
            screenshotsDirectory: tempDir.appendingPathComponent("screenshots")
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeViewModel(
        targets: [ConductorTarget] = [ConductorFixtures.target],
        defaultId: String? = "sess-1"
    ) -> CaptureViewModel {
        CaptureViewModel(
            store: store,
            transcriptionServiceFactory: { FakeTranscriptionService() },
            micPermissionStatus: { .granted },
            speechPermissionStatus: { .granted },
            conductorTargetsProvider: { targets },
            defaultConductorTargetId: { defaultId }
        )
    }

    private func makeController(
        recorder: SendRecorder,
        authState: AuthState = .signedOut,
        requestSignIn: @escaping @MainActor () -> Void = {}
    ) async throws -> CapturePanelController {
        let controller = CapturePanelController(
            store: store,
            micPermissionStatus: { .granted },
            speechPermissionStatus: { .granted },
            transcriptionServiceFactory: { FakeTranscriptionService() },
            authStateProvider: { authState },
            requestSignIn: requestSignIn,
            conductorTargetsProvider: { [ConductorFixtures.target] },
            defaultConductorTargetId: { "sess-1" },
            sendToConductor: { await recorder.send($0, $1, $2) },
            windowOps: .noop
        )
        controller.trigger()
        try await Whistle_waitUntil { controller.isPanelOpen }
        return controller
    }

    // MARK: Selection

    func testDestinationDefaultsToLastUsedConductorWhenStillSaved() throws {
        try store.saveProjectsSnapshot([project])
        let other = ConductorTarget(sessionId: "sess-2", name: "Other")
        try store.setLastUsedDestination(.conductor(sessionId: "sess-2"))
        let viewModel = makeViewModel(targets: [ConductorFixtures.target, other])

        viewModel.beginCapture()

        XCTAssertEqual(viewModel.selectedDestination, .conductor(sessionId: "sess-2"))
    }

    func testDestinationFallsBackToDefaultConductorThenProject() throws {
        try store.saveProjectsSnapshot([project])
        try store.setLastUsedDestination(.conductor(sessionId: "removed"))

        let withConductor = makeViewModel()
        withConductor.beginCapture()
        XCTAssertEqual(withConductor.selectedDestination, .conductor(sessionId: "sess-1"))

        let withoutConductor = makeViewModel(targets: [], defaultId: nil)
        withoutConductor.beginCapture()
        XCTAssertEqual(withoutConductor.selectedDestination, .project(id: "proj-1"))
    }

    func testProjectsUpdateDoesNotOverrideConductorSelection() async throws {
        let viewModel = makeViewModel()
        viewModel.beginCapture()

        try store.saveProjectsSnapshot([project])
        try await Whistle_waitUntil { viewModel.projects.count == 1 }

        XCTAssertEqual(viewModel.selectedDestination, .conductor(sessionId: "sess-1"))
    }

    // MARK: Payload and gating

    func testCanSubmitIsFalseForConductorDestinationWithScreenshotOnly() {
        let viewModel = makeViewModel()
        viewModel.beginCapture()
        viewModel.attachScreenshot(Data([0xFF, 0xD8, 0xFF, 0xD9]))

        XCTAssertFalse(viewModel.canSubmit)
        XCTAssertNil(viewModel.conductorPayload())
    }

    func testConductorPayloadJoinsTranscriptAndNotesAndUsesClientIdAsMessageId() {
        let viewModel = makeViewModel()
        viewModel.beginCapture()
        viewModel.transcriptText = "idea"
        viewModel.notesText = "note"

        let payload = viewModel.conductorPayload()

        XCTAssertEqual(payload?.sessionId, "sess-1")
        XCTAssertEqual(payload?.messageId, viewModel.clientId.lowercased())
        XCTAssertEqual(payload?.text, "idea\n\nnote")
    }

    func testAuthNoticeHiddenWhenConductorSelectedAndShownWhenProjectSelected() throws {
        try store.saveProjectsSnapshot([project])
        let viewModel = makeViewModel()
        viewModel.updateSubmissionAuthState(.signedOut)
        viewModel.beginCapture()
        XCTAssertNil(viewModel.submissionAuthNotice)

        viewModel.selectDestination(.project(id: "proj-1"))
        XCTAssertEqual(viewModel.submissionAuthNotice?.actionTitle, "Sign In")

        viewModel.selectDestination(.conductor(sessionId: "sess-1"))
        XCTAssertNil(viewModel.submissionAuthNotice)
    }

    // MARK: Submit

    func testSubmitToConductorWhileSignedOutSendsWithoutSignInPrompt() async throws {
        let recorder = SendRecorder()
        var signInRequests = 0
        let controller = try await makeController(recorder: recorder, requestSignIn: { signInRequests += 1 })
        controller.currentViewModel?.transcriptText = "ship it"

        controller.submitCurrentForTesting()
        try await Whistle_waitUntil { !controller.isPanelOpen }

        XCTAssertEqual(recorder.calls.map(\.text), ["ship it"])
        XCTAssertEqual(signInRequests, 0)
    }

    func testSubmitToConductorSuccessClosesPanelAndFiresOnCaptureSubmittedAndQueuesNoDraft() async throws {
        let recorder = SendRecorder()
        let controller = try await makeController(recorder: recorder, authState: .signedIn)
        var submitted: [String] = []
        controller.onCaptureSubmitted = { submitted.append($0) }
        controller.currentViewModel?.transcriptText = "ship it"
        let clientId = controller.currentViewModel?.clientId

        controller.submitCurrentForTesting()
        try await Whistle_waitUntil { !submitted.isEmpty }

        XCTAssertEqual(submitted, [clientId])
        XCTAssertFalse(controller.isPanelOpen)
        XCTAssertFalse(controller.hasPreservedDraft)
        XCTAssertTrue(try store.allDrafts().isEmpty)
        XCTAssertEqual(try store.lastUsedDestination(), .conductor(sessionId: "sess-1"))
    }

    func testSubmitToConductorFailureKeepsPanelOpenWithDraftAndNotice() async throws {
        let recorder = SendRecorder()
        let failure = ConductorSendFailure(message: "Can't reach Conductor.", action: .retry)
        recorder.result = .failure(failure)
        let controller = try await makeController(recorder: recorder)
        controller.currentViewModel?.transcriptText = "keep me"

        controller.submitCurrentForTesting()
        try await Whistle_waitUntil { controller.currentViewModel?.conductorNotice != nil }

        XCTAssertTrue(controller.isPanelOpen)
        XCTAssertEqual(controller.currentViewModel?.conductorNotice, failure)
        XCTAssertEqual(controller.currentViewModel?.transcriptText, "keep me")
        XCTAssertEqual(controller.currentViewModel?.isSendingToConductor, false)
    }

    func testRetryAfterFailureReusesSameMessageId() async throws {
        let recorder = SendRecorder()
        recorder.result = .failure(ConductorSendFailure(message: "Timed out.", action: .retry))
        let controller = try await makeController(recorder: recorder)
        controller.currentViewModel?.transcriptText = "keep me"
        controller.submitCurrentForTesting()
        try await Whistle_waitUntil { controller.currentViewModel?.conductorNotice != nil }

        recorder.result = .success(())
        controller.conductorNoticeActionForTesting()
        try await Whistle_waitUntil { !controller.isPanelOpen }

        XCTAssertEqual(recorder.calls.count, 2)
        XCTAssertEqual(recorder.calls[0].messageId, recorder.calls[1].messageId)
    }

    func testSecondSubmitWhileSendInFlightIsIgnored() async throws {
        let recorder = SendRecorder()
        recorder.hold = true
        let controller = try await makeController(recorder: recorder)
        controller.currentViewModel?.transcriptText = "once"

        controller.submitCurrentForTesting()
        try await Whistle_waitUntil { recorder.calls.count == 1 }
        controller.submitCurrentForTesting()
        recorder.release()
        try await Whistle_waitUntil { !controller.isPanelOpen }

        XCTAssertEqual(recorder.calls.count, 1)
    }

    func testSubmitToProjectStillRequiresSignIn() async throws {
        try store.saveProjectsSnapshot([project])
        let recorder = SendRecorder()
        var signInRequests = 0
        let controller = try await makeController(recorder: recorder, requestSignIn: { signInRequests += 1 })
        controller.currentViewModel?.transcriptText = "cloud idea"
        controller.currentViewModel?.selectDestination(.project(id: "proj-1"))

        controller.submitCurrentForTesting()

        XCTAssertEqual(signInRequests, 1)
        XCTAssertTrue(controller.isPanelOpen)
        XCTAssertTrue(recorder.calls.isEmpty)
        XCTAssertTrue(try store.allDrafts().isEmpty)
    }
}
