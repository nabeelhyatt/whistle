// LoopbackBrowserFlow.swift
// The browser half of Conductor sign-in: a one-shot HTTP listener bound to
// 127.0.0.1 that receives the OAuth redirect, with the sign-in page opened in
// the default browser (where the user's Conductor session already lives).
// The listener lives for one sign-in only. Not unit-tested (real sockets);
// covered by MANUAL-QA.

import AppKit
import Foundation
import Network
import WhistleCore

final class LoopbackBrowserFlow: OAuthBrowserFlow, @unchecked Sendable {
    /// Tried first so a stored client registration (keyed by redirect URI)
    /// stays valid across sign-ins.
    static let preferredPort: UInt16 = 47823
    private static let host = "127.0.0.1"
    private static let callbackPath = "/callback"
    private static let timeout: TimeInterval = 5 * 60
    private static let maxRequestBytes = 64 * 1024

    /// Serializes all mutable state and every Network callback.
    private let queue = DispatchQueue(label: "build.conductor.whistle.oauth-loopback")
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var pending: CheckedContinuation<URL, Error>?
    /// Set when the flow finished before `authorize` started waiting.
    private var outcome: Result<URL, Error>?
    /// Invalidates the timeout of an earlier flow.
    private var generation = 0

    func prepare() async throws -> URL {
        cancel()
        do {
            try await start(on: NWEndpoint.Port(rawValue: Self.preferredPort)!)
        } catch is ConductorConnectionError {
            throw ConductorConnectionError.signInCancelled
        } catch {
            try await start(on: .any)
        }
        let port = queue.sync { self.port }
        guard let url = URL(string: "http://\(Self.host):\(port)\(Self.callbackPath)") else {
            throw ConductorConnectionError.authorizationFailed("Couldn't start the local sign-in listener")
        }
        return url
    }

    func authorize(_ url: URL) async throws -> URL {
        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
        guard opened else {
            cancel()
            throw ConductorConnectionError.authorizationFailed("Couldn't open your browser")
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let outcome = self.outcome {
                    self.outcome = nil
                    continuation.resume(with: outcome)
                    return
                }
                guard self.listener != nil else {
                    continuation.resume(throwing: ConductorConnectionError.signInCancelled)
                    return
                }
                self.pending = continuation
                let generation = self.generation
                self.queue.asyncAfter(deadline: .now() + Self.timeout) {
                    guard generation == self.generation else { return }
                    self.finish(.failure(ConductorConnectionError.signInTimedOut))
                }
            }
        }
    }

    func cancel() {
        queue.sync {
            guard listener != nil || pending != nil else { return }
            finish(.failure(ConductorConnectionError.signInCancelled))
        }
    }

    // MARK: - Listener (queue-confined)

    private func start(on requestedPort: NWEndpoint.Port) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(Self.host), port: requestedPort)
                let listener: NWListener
                do {
                    listener = try NWListener(using: parameters)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                self.generation &+= 1
                self.outcome = nil
                self.listener = listener

                var resumed = false
                func resume(_ result: Result<Void, Error>) {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    switch state {
                    case .ready:
                        self?.port = listener?.port?.rawValue ?? 0
                        resume(.success(()))
                    case let .failed(error), let .waiting(error):
                        listener?.cancel()
                        if self?.listener === listener { self?.listener = nil }
                        resume(.failure(error))
                    case .cancelled:
                        resume(.failure(ConductorConnectionError.signInCancelled))
                    default:
                        break
                    }
                }
                listener.start(queue: self.queue)
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            // Read the whole header block so closing doesn't reset the
            // connection before the browser has the response.
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.respond(on: connection, request: buffer)
            } else if error != nil || isComplete || buffer.count > Self.maxRequestBytes {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(on connection: NWConnection, request: Data) {
        // Request line: "GET /callback?code=…&state=… HTTP/1.1"
        let parts = String(decoding: request, as: UTF8.self)
            .prefix { $0 != "\r\n" && $0 != "\n" }
            .split(separator: " ")
        let callback = parts.count >= 2
            ? URL(string: "http://\(Self.host):\(port)\(parts[1])")
            : nil

        // Browsers also probe /favicon.ico; keep waiting through those.
        guard listener != nil, let callback, callback.path == Self.callbackPath else {
            send(status: "404 Not Found", body: "", on: connection)
            return
        }
        send(
            status: "200 OK",
            body: "<!doctype html><meta charset=\"utf-8\"><title>Whistle</title>"
                + "<body style=\"font-family:-apple-system;text-align:center;padding:4em\">"
                + "<p>Whistle is connected. You can close this tab.</p>",
            on: connection
        )
        finish(.success(callback))
    }

    private func send(status: String, body: String, on connection: NWConnection) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Stops the listener and hands `result` to `authorize`, now or when it
    /// starts waiting.
    private func finish(_ result: Result<URL, Error>) {
        generation &+= 1
        listener?.cancel()
        listener = nil
        if let pending {
            self.pending = nil
            pending.resume(with: result)
        } else {
            outcome = result
        }
    }
}
