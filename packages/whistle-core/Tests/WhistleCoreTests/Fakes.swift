// Fakes.swift
// Test doubles shared across WhistleCoreTests. No network, no real Convex —
// per plan U5: "Fake ConvexService via the protocol — no network in tests."

import Foundation
import XCTest
@testable import WhistleCore

// MARK: - FakeConvexService

/// In-memory `ConvexServiceProtocol` double. Every method is scriptable via
/// closures/properties so individual tests can simulate specific failures
/// (e.g. `captures.create` throwing) without any real I/O.
final class FakeConvexService: ConvexServiceProtocol, @unchecked Sendable {
    // MARK: Scripting hooks

    /// Called for every `capturesCreate`; return a storageId or throw.
    var onCapturesCreate: (@Sendable (CaptureCreateInput) async throws -> String) = { input in
        "server-\(input.clientId)"
    }
    /// Called for every `filesGenerateUploadUrl`; return a URL string or throw.
    var onGenerateUploadUrl: (@Sendable () async throws -> String) = {
        "https://example.convex.cloud/upload/fake"
    }

    // MARK: Call recording (for assertions)

    private let lock = NSLock()
    private(set) var capturesCreateCalls: [CaptureCreateInput] = []
    private(set) var generateUploadUrlCallCount = 0
    private(set) var markOpenedCalls: [String] = []
    private(set) var archiveCalls: [String] = []
    private(set) var retryCalls: [String] = []

    private func record<T>(_ mutate: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return mutate()
    }

    // MARK: users

    func usersEnsure() async throws -> String { "user-1" }

    var usersMeResult = UserSelfSnapshot(email: "fake@example.com", authSubject: "auth0|fake-user-1")
    func usersMe() async throws -> UserSelfSnapshot { usersMeResult }

    // MARK: settings

    var settingsSnapshot = SettingsSnapshot(
        defaultProjectId: nil, agent: "claude", model: nil, screenshotsEnabled: true, hasKey: false, lastFour: nil
    )

    func settingsGet() async throws -> SettingsSnapshot { settingsSnapshot }
    func settingsUpdate(_ patch: SettingsPatch) async throws {}

    // MARK: conductor

    var validateKeyResult = true
    func conductorValidateKey() async throws -> Bool { validateKeyResult }

    /// Scripted result for `conductorSetAndValidateKey` — defaults to a
    /// successful prod validation with no project-set change.
    var setAndValidateKeyResult: Result<ConductorSetAndValidateResult, Error> = .success(
        ConductorSetAndValidateResult(ok: true, environment: .prod, projectsChanged: false, error: nil)
    )
    private(set) var setAndValidateKeyCalls: [String] = []
    func conductorSetAndValidateKey(key: String) async throws -> ConductorSetAndValidateResult {
        _ = record { setAndValidateKeyCalls.append(key) }
        return try setAndValidateKeyResult.get()
    }

    private(set) var refreshProjectsCallCount = 0
    func conductorRefreshProjects() async throws {
        _ = record { refreshProjectsCallCount += 1 }
    }

    // MARK: projects

    private var projectsContinuations: [UUID: AsyncStream<[Project]>.Continuation] = [:]
    func projectsList() -> AsyncStream<[Project]> {
        AsyncStream { continuation in
            let id = UUID()
            self.lock.lock()
            self.projectsContinuations[id] = continuation
            self.lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.projectsContinuations.removeValue(forKey: id)
                self?.lock.unlock()
            }
        }
    }

    /// `projectsList()`'s continuation is only registered once something
    /// actually starts iterating the stream (e.g. once
    /// `ProjectsSyncCoordinator.start()`'s unstructured `Task` gets
    /// scheduled) -- since that's asynchronous, a caller that immediately
    /// does `coordinator.start(); convex.yieldProjects(...)` synchronously
    /// can otherwise race ahead of subscription and drop the yield (no
    /// continuation registered yet to receive it). Bounded-wait for a
    /// subscriber first, mirroring `FakeHistoryConvexService.yield`'s same
    /// fix for the identical race on `capturesListRecent`.
    func yieldProjects(_ projects: [Project], timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while activeProjectsSubscriptionCount == 0 {
            if Date() >= deadline {
                XCTFail("FakeConvexService.yieldProjects timed out waiting for a subscriber")
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        let continuations = record { Array(projectsContinuations.values) }
        continuations.forEach { $0.yield(projects) }
    }

    var activeProjectsSubscriptionCount: Int {
        record { projectsContinuations.count }
    }

    func finishProjectSubscriptions() {
        let continuations = record { Array(projectsContinuations.values) }
        continuations.forEach { $0.finish() }
    }

    // MARK: templates

    var templateSnapshot = TemplateSnapshot(body: "default", isCustomized: false, updatedAt: Date(timeIntervalSince1970: 0))
    func templatesGet() async throws -> TemplateSnapshot { templateSnapshot }
    func templatesUpdate(body: String) async throws {}
    func templatesReset() async throws {}

    // MARK: files

    func filesGenerateUploadUrl() async throws -> String {
        _ = record { generateUploadUrlCallCount += 1 }
        return try await onGenerateUploadUrl()
    }

    // MARK: captures

    func capturesCreate(_ input: CaptureCreateInput) async throws -> String {
        _ = record { capturesCreateCalls.append(input) }
        return try await onCapturesCreate(input)
    }

    private var listRecentContinuation: AsyncStream<[ServerCaptureRecord]>.Continuation?
    func capturesListRecent(limit: Int) -> AsyncStream<[ServerCaptureRecord]> {
        AsyncStream { continuation in
            self.listRecentContinuation = continuation
        }
    }

    func yieldListRecent(_ records: [ServerCaptureRecord]) {
        listRecentContinuation?.yield(records)
    }

    var capturesListResult: [ServerCaptureRecord] = []
    func capturesList() async throws -> [ServerCaptureRecord] { capturesListResult }

    var capturesGetResult: ServerCaptureRecord?
    func capturesGet(id: String) async throws -> ServerCaptureRecord? { capturesGetResult }

    func capturesRetry(id: String) async throws {
        _ = record { retryCalls.append(id) }
    }

    func capturesDeleteScreenshot(id: String) async throws {}

    func capturesMarkOpened(id: String) async throws {
        _ = record { markOpenedCalls.append(id) }
    }

    func capturesArchive(id: String) async throws {
        _ = record { archiveCalls.append(id) }
    }
}

// MARK: - FakeScreenshotUploader

final class FakeScreenshotUploader: ScreenshotUploading, @unchecked Sendable {
    var onUpload: (@Sendable (Data, URL) async throws -> String) = { _, _ in "fake-storage-id" }
    private let lock = NSLock()
    private(set) var uploadCallCount = 0

    func upload(data: Data, to uploadUrl: URL) async throws -> String {
        lock.lock()
        uploadCallCount += 1
        lock.unlock()
        return try await onUpload(data, uploadUrl)
    }
}

// MARK: - FakeNetworkMonitor

final class FakeNetworkMonitor: NetworkMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var online: Bool
    private var continuations: [AsyncStream<Bool>.Continuation] = []

    init(online: Bool = true) {
        self.online = online
    }

    var isOnline: Bool {
        get async {
            lock.lock()
            defer { lock.unlock() }
            return online
        }
    }

    func setOnline(_ value: Bool) {
        lock.lock()
        online = value
        let current = continuations
        lock.unlock()
        for continuation in current {
            continuation.yield(value)
        }
    }

    func pathUpdates() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            lock.lock()
            continuations.append(continuation)
            let current = online
            lock.unlock()
            continuation.yield(current)
        }
    }
}

// MARK: - Test helpers

enum TestSupport {
    /// Creates a `CaptureStore` backed by a real temp-file SQLite DB (per
    /// plan U5: "state round-trips through a real temp SQLite db"), plus a
    /// scratch screenshots directory. Both are under a fresh temp directory
    /// per call so tests never collide.
    static func makeStore() throws -> (store: CaptureStore, tempDir: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whistle-core-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("test.sqlite").path
        let screenshotsDir = tempDir.appendingPathComponent("screenshots")
        let store = try CaptureStore(path: dbPath, screenshotsDirectory: screenshotsDir)
        return (store, tempDir)
    }

    static func makeDraft(
        clientId: String = UUID().uuidString,
        transcript: String = "a transcript",
        notes: String = "",
        screenshotPath: String? = nil,
        projectId: String = "proj-1",
        projectName: String = "Project One",
        capturedAt: Date = Date()
    ) -> CaptureDraft {
        CaptureDraft(
            clientId: clientId,
            transcript: transcript,
            notes: notes,
            screenshotPath: screenshotPath,
            projectId: projectId,
            projectName: projectName,
            agent: "claude",
            model: nil,
            capturedAt: capturedAt,
            localState: .queued
        )
    }

    static func makeServerRecord(
        id: String = UUID().uuidString,
        clientId: String = UUID().uuidString,
        status: CaptureServerStatus,
        errorCode: CaptureErrorCode? = nil,
        error: String? = nil,
        clarifyingQuestions: [String]? = nil,
        openedAt: Date? = nil,
        archivedAt: Date? = nil
    ) -> ServerCaptureRecord {
        ServerCaptureRecord(
            id: id,
            userId: "user-1",
            clientId: clientId,
            transcript: "t",
            notes: "n",
            projectId: "proj-1",
            projectName: "Project One",
            agent: "claude",
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            status: status,
            errorCode: errorCode,
            error: error,
            clarifyingQuestions: clarifyingQuestions,
            openedAt: openedAt,
            archivedAt: archivedAt
        )
    }
}

// MARK: - FakeMCPHTTPTransport

/// Scripted `MCPHTTPTransport`, keyed by URL plus JSON-RPC method (`nil` for
/// plain HTTP such as metadata and token requests). Replies for a key are
/// consumed in order; the last one repeats. Unscripted requests get a 404.
final class FakeMCPHTTPTransport: MCPHTTPTransport, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
        var error: URLError.Code?
        /// Wraps `body` as the JSON-RPC result for the request's id.
        var isRPCResult = false
        var asSSE = false
        var gate: TestGate?

        static func json(_ body: String, status: Int = 200) -> Reply {
            Reply(status: status, headers: ["Content-Type": "application/json"], body: body)
        }

        static func result(_ result: String, headers: [String: String] = [:], sse: Bool = false) -> Reply {
            var reply = Reply(headers: headers, body: result, isRPCResult: true, asSSE: sse)
            reply.headers["Content-Type"] = sse ? "text/event-stream" : "application/json"
            return reply
        }

        static func status(_ status: Int, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers)
        }

        static func failure(_ code: URLError.Code) -> Reply {
            Reply(error: code)
        }
    }

    private let lock = NSLock()
    private var scripts: [String: [Reply]] = [:]
    private var recorded: [URLRequest] = []
    private var waiters: [(key: String, count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    private static func key(_ url: String, _ method: String?) -> String {
        "\(url) \(method ?? "")"
    }

    static func rpcBody(of request: URLRequest) -> JSONValue? {
        guard let body = request.httpBody,
              let value = try? JSONDecoder().decode(JSONValue.self, from: body),
              value["jsonrpc"] != nil
        else { return nil }
        return value
    }

    func script(_ url: String, _ method: String? = nil, _ replies: Reply...) {
        lock.lock()
        defer { lock.unlock() }
        scripts[Self.key(url, method)] = replies
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func requests(to url: String, _ method: String? = nil) -> [URLRequest] {
        requests.filter { matches($0, Self.key(url, method)) }
    }

    /// Suspends until `count` requests for the key have been received.
    func waitForRequestCount(_ count: Int, to url: String, _ method: String? = nil) async {
        let key = Self.key(url, method)
        await withCheckedContinuation { continuation in
            register(key, count, continuation)
        }
    }

    private func register(_ key: String, _ count: Int, _ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if recorded.filter({ matches($0, key) }).count >= count {
            lock.unlock()
            continuation.resume()
        } else {
            waiters.append((key, count, continuation))
            lock.unlock()
        }
    }

    private func matches(_ request: URLRequest, _ key: String) -> Bool {
        Self.key(request.url!.absoluteString, Self.rpcBody(of: request)?["method"]?.stringValue) == key
    }

    private func take(_ request: URLRequest) -> Reply {
        lock.lock()
        recorded.append(request)
        let key = Self.key(request.url!.absoluteString, Self.rpcBody(of: request)?["method"]?.stringValue)
        var reply: Reply
        if var queue = scripts[key], !queue.isEmpty {
            reply = queue.count > 1 ? queue.removeFirst() : queue[0]
            scripts[key] = queue
        } else if key.hasSuffix(" notifications/initialized") {
            reply = .status(202)
        } else {
            reply = .status(404)
        }
        let ready = waiters.filter { waiter in
            recorded.filter { matches($0, waiter.key) }.count >= waiter.count
        }
        waiters.removeAll { waiter in
            recorded.filter { matches($0, waiter.key) }.count >= waiter.count
        }
        lock.unlock()
        ready.forEach { $0.continuation.resume() }
        return reply
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = take(request)
        await reply.gate?.wait()
        if let error = reply.error { throw URLError(error) }
        var body = reply.body
        if reply.isRPCResult, case let .int(id)? = Self.rpcBody(of: request)?["id"] {
            body = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(body)}"
            if reply.asSSE { body = "event: message\ndata: \(body)\n\n" }
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
        )!
        return (Data(body.utf8), response)
    }
}

/// A one-shot latch for holding a fake reply until the test is ready.
actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

// MARK: - FakeOAuthBrowserFlow

final class FakeOAuthBrowserFlow: OAuthBrowserFlow, @unchecked Sendable {
    var redirectURI = URL(string: "http://127.0.0.1:47823/callback")!
    /// Thrown from `authorize` instead of returning a callback.
    var authorizeError: Error?
    private(set) var authorizationURLs: [URL] = []
    private(set) var cancelCount = 0

    func prepare() async throws -> URL { redirectURI }

    func authorize(_ url: URL) async throws -> URL {
        authorizationURLs.append(url)
        if let authorizeError { throw authorizeError }
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "state" }?.value ?? ""
        return URL(string: "\(redirectURI.absoluteString)?code=auth-code&state=\(state)")!
    }

    func cancel() { cancelCount += 1 }
}
