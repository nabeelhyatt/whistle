import XCTest
@testable import Whistle
@testable import WhistleCore

@MainActor
final class ConductorControllerTests: XCTestCase {
    private var transport = FakeConductorTransport()

    override func setUp() {
        transport = FakeConductorTransport()
    }

    private func connectedController(
        store: CountingCredentialStore = CountingCredentialStore(ConductorFixtures.credentials),
        settings: InMemoryConductorSettingsStore = InMemoryConductorSettingsStore(ConductorFixtures.connectedSettings)
    ) -> ConductorController {
        ConductorFixtures.controller(transport: transport, settings: settings, credentials: store)
    }

    func testInitialStateDerivesFromSettingsWithoutTouchingCredentialStore() {
        let store = CountingCredentialStore(ConductorFixtures.credentials)

        XCTAssertEqual(connectedController(store: store).state, .connected)
        XCTAssertEqual(connectedController(
            store: store,
            settings: InMemoryConductorSettingsStore(ConductorSettings(serverURL: URL(string: ConductorFixtures.address)))
        ).state, .disconnected)
        XCTAssertEqual(connectedController(store: store, settings: InMemoryConductorSettingsStore()).state, .notConfigured)

        XCTAssertEqual(store.loadCount, 0)
        XCTAssertTrue(transport.methods.isEmpty)
    }

    func testConnectSuccessMovesToConnectedAndPersistsHasConnected() async {
        let settings = InMemoryConductorSettingsStore()
        let controller = ConductorFixtures.controller(transport: transport, settings: settings)

        let saved = await controller.setServerAddress(ConductorFixtures.address)
        XCTAssertTrue(saved)
        await controller.connect()

        XCTAssertEqual(controller.state, .connected)
        XCTAssertTrue(settings.load().hasConnected)
    }

    func testConnectFailureWhenUnreachableSetsUnreachableWithMessage() async {
        transport.isUnreachable = true
        let controller = ConductorFixtures.controller(transport: transport)
        await controller.setServerAddress(ConductorFixtures.address)

        await controller.connect()

        guard case let .unreachable(message) = controller.state else {
            return XCTFail("expected .unreachable, got \(controller.state)")
        }
        XCTAssertEqual(controller.lastErrorMessage, message)
    }

    func testCancelConnectReturnsToPreviousStateWithoutError() async throws {
        transport.requiresAuth = true
        let browser = SuspendingBrowserFlow()
        let controller = ConductorFixtures.controller(transport: transport, browser: browser)
        await controller.setServerAddress(ConductorFixtures.address)

        let connecting = Task { await controller.connect() }
        try await Whistle_waitUntil { browser.isAuthorizing }
        XCTAssertEqual(controller.state, .connecting)
        controller.cancelConnect()
        await connecting.value

        XCTAssertEqual(controller.state, .disconnected)
        XCTAssertNil(controller.lastErrorMessage)
    }

    func testChangingOnlyThePortKeepsCredentialsAndTargets() async {
        let store = CountingCredentialStore(ConductorFixtures.credentials)
        let controller = connectedController(store: store)

        await controller.setServerAddress("http://127.0.0.1:6000/app-mcp")

        XCTAssertEqual(controller.serverAddress, "http://127.0.0.1:6000/app-mcp")
        XCTAssertNotNil(store.peek())
        XCTAssertEqual(controller.targets, [ConductorFixtures.target])
        XCTAssertEqual(controller.state, .connected)
    }

    func testChangingHostClearsCredentials() async {
        let store = CountingCredentialStore(ConductorFixtures.credentials)
        let controller = connectedController(store: store)

        await controller.setServerAddress("http://localhost:5000/app-mcp")

        XCTAssertNil(store.peek())
        XCTAssertEqual(controller.state, .disconnected)
    }

    func testAddTargetFromValidLinkStoresNameAndBecomesDefault() async {
        let settings = InMemoryConductorSettingsStore(ConductorSettings(
            serverURL: URL(string: ConductorFixtures.address), hasConnected: true
        ))
        let controller = connectedController(settings: settings)

        let added = await controller.addTarget(fromLink: "conductor://workspace?id=ws-1&session=sess-1")

        XCTAssertTrue(added)
        XCTAssertEqual(controller.targets.map(\.name), ["Whistle Conductor"])
        XCTAssertEqual(controller.targets.first?.workspaceId, "ws-1")
        XCTAssertEqual(controller.defaultTargetId, "sess-1")
        XCTAssertEqual(settings.load().targets, controller.targets)
    }

    func testAddTargetWithMissingSessionShowsErrorAndStoresNothing() async {
        let controller = connectedController()
        controller.removeTarget(id: "sess-1")

        let added = await controller.addTarget(fromLink: "conductor://workspace?id=ws-1&session=gone")

        XCTAssertFalse(added)
        XCTAssertEqual(controller.lastErrorMessage, "Whistle couldn't find that chat on this Mac.")
        XCTAssertTrue(controller.targets.isEmpty)
    }

    func testAddTargetWithConductorIdOnlyLinkShowsGuidance() async {
        let controller = connectedController()

        let added = await controller.addTarget(fromLink: "conductor://conductor?id=abc")

        XCTAssertFalse(added)
        XCTAssertEqual(controller.lastErrorMessage, ConductorLink.conductorIdOnlyGuidance)
    }

    func testSendReauthFailureMovesStateToReauthRequired() async {
        transport.rejectsTokens = true
        let controller = connectedController()

        let result = await controller.send(text: "hi", messageId: "m", to: "sess-1")

        guard case let .failure(failure) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.action, .reconnect)
        XCTAssertEqual(controller.state, .reauthRequired)
    }

    func testDisconnectKeepsAddressAndTargets() async {
        let store = CountingCredentialStore(ConductorFixtures.credentials)
        let controller = connectedController(store: store)

        await controller.disconnect()

        XCTAssertEqual(controller.state, .disconnected)
        XCTAssertNil(store.peek())
        XCTAssertEqual(controller.serverAddress, ConductorFixtures.address)
        XCTAssertEqual(controller.targets, [ConductorFixtures.target])
    }
}
